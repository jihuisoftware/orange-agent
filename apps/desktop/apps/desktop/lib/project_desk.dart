part of 'project_report_panel.dart';

class ProjectDeskPanel extends StatefulWidget {
  const ProjectDeskPanel({
    super.key,
    required this.handle,
    required this.workspace,
    required this.editings,
    required this.creations,
    required this.onExit,
    this.takeDraft,
    this.savedInput,
  });
  final String handle;
  final WorkspaceView workspace;
  final List<EditingAccessView> editings;
  final List<CreationAccessView> creations;
  final VoidCallback onExit;
  final ProjectDraft? Function()? takeDraft;
  final ProjectInputRef? Function(ProjectDraft)? savedInput;
  @override
  State<ProjectDeskPanel> createState() => _DeskState();
}

class _DeskState extends State<ProjectDeskPanel> with WidgetsBindingObserver {
  final code = TextEditingController(),
      goal = TextEditingController(),
      deviceGoal = TextEditingController(),
      declarations = TextEditingController();
  final reviewed = <String>{};
  final nextReview = GlobalKey();
  final reviewButton = GlobalKey();
  ProjectDeskView? session;
  final scopeTests = TextEditingController();
  bool suggestingTests = false;
  String? suggestionNote;
  Future<void> suggestTests() async {
    final project = linkedProject, original = session;
    if (project == null ||
        original == null ||
        suggestingTests ||
        busy != null ||
        confirming) {
      return;
    }
    if (scopeTests.text.isNotEmpty) {
      setState(() => suggestionNote = '保留了当前测试路径。清空后可重新推荐。');
      return;
    }
    final n = epoch;
    setState(() {
      suggestingTests = true;
      suggestionNote = null;
    });
    try {
      final tests = await studio.suggestStudioTests(
        handle: widget.handle,
        projectId: project,
        scope: scope,
      );
      if (!live(n) ||
          original != session ||
          project != linkedProject ||
          scopeTests.text.isNotEmpty) {
        return;
      }
      setState(() {
        scopeTests.text = tests.join('\n');
        suggestionNote = tests.isEmpty
            ? '未找到直接导入这些文件的 Flutter 测试。'
            : '已选 ${tests.length} 个相关测试。核对后再运行。';
      });
    } catch (e) {
      if (live(n)) {
        setState(
          () => suggestionNote =
              e is BridgeError && e.code == 'DESK_INDEX_AMBIGUOUS'
              ? '命中多个包，请缩小源码目录。'
              : '请先在关联项目中重新查找 Dart 符号，再选择测试。',
        );
      }
    } finally {
      if (mounted) setState(() => suggestingTests = false);
    }
  }

  ProjectDraft? staged;
  ProjectDraft? opening;
  ProjectInputRef? recoverable;
  ProjectInputRef? restored;
  Timer? recoveryTimeout;
  bool away = false;
  String? linkedProject;
  ProjectDiagnosisView? diagnosis;
  String? diagnosisObjective;
  bool diagnosing = false, pauseDiagnosis = false;
  void updateDiagnosis(VoidCallback change) => setState(change);
  ProjectGoalView? plan;
  int budget = 6;
  bool deleting = false;
  bool remoteOpen = false;
  bool pauseRepair = false;
  CodexRepairLoop? agentLoop;
  CheckedDeviceBatch? checkedDeviceBatch;
  final List<String> agentTrace = [];
  String? repairTask;
  bool autoRoles = false, pauseAfterRole = false;
  String? attemptedRevision;
  int syncFailures = 0;
  ModalRoute<node.OwnedDevice>? devicePicker;
  ProjectReportView? result;
  String? sourceRetry;
  String? note, busy;
  int epoch = 0;
  bool confirming = false;
  Timer? timer, expiry, gitWatch;
  ProjectGitView? comparison;
  ProjectIndexDiff? indexedChanges;
  String? gitError;
  void forgetGit() {
    gitWatch?.cancel();
    gitError = null;
    comparison = null;
    indexedChanges = null;
  }

  int advanceEpoch() {
    forgetGit();
    agentTrace.clear();
    checkedDeviceBatch = null;
    return ++epoch;
  }

  WorkspaceView get workspace => widget.workspace;
  HostWorkspaceRef get scope => HostWorkspaceRef(
    workspaceId: workspace.workspaceId,
    permissionVersion: workspace.permissionVersion,
    sessionToken: workspace.sessionToken!,
  );
  String? get edit => editingToken(widget);
  String? editingToken(ProjectDeskPanel panel) => panel.editings
      .where(
        (p) =>
            p.permissionActive &&
            p.workspaceId == workspace.workspaceId &&
            p.sessionToken != null,
      )
      .firstOrNull
      ?.sessionToken;
  String? get create => creationToken(widget);
  String? creationToken(ProjectDeskPanel panel) => panel.creations
      .where(
        (p) =>
            p.permissionActive &&
            p.workspaceId == workspace.workspaceId &&
            p.sessionToken != null,
      )
      .firstOrNull
      ?.sessionToken;
  bool live(int id) => mounted && id == epoch;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final request = widget.takeDraft?.call();
    if (request != null &&
        request.workspace == workspace &&
        request.handle == widget.handle &&
        (request.text.isEmpty || validProjectInput(request.text))) {
      if (request.text.isEmpty) {
        opening = request;
      } else {
        staged = request;
      }
    }
  }

  @override
  void didUpdateWidget(ProjectDeskPanel old) {
    super.didUpdateWidget(old);
    if (old.workspace != workspace || old.handle != widget.handle) {
      release(old.handle);
    } else if (editingToken(old) != edit || creationToken(old) != create) {
      if (confirming) expiry?.cancel();
      confirming = false;
      reviewed.clear();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!mounted) return;
    if (state == AppLifecycleState.resumed) {
      if (away) setState(() => away = false);
      return;
    }
    if (away) return;
    away = true;
    final picker = devicePicker;
    if (picker != null && picker.isCurrent) picker.navigator?.pop();
    // Switching to Terminal before pairing must never detach an expected
    // task, carry test consent across focus loss or restore a live session.
    final waiting = session == null;
    final link = waiting ? opening : null;
    final input = staged;
    final source = waiting && input != null
        ? widget.savedInput?.call(input)
        : null;
    setState(() {
      release(widget.handle, keepReference: waiting && recoverable != null);
      opening = link;
      if (source != null) {
        recoverable = source;
        recoveryTimeout = Timer(const Duration(minutes: 2), () {
          if (mounted) setState(() => recoverable = null);
        });
      }
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    release(widget.handle);
    for (final c in [code, goal, deviceGoal, declarations, scopeTests]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> close(String handle, String id) async {
    try {
      await closeProjectDesk(handle: handle, session: id);
    } on BridgeError catch (e) {
      if (e.code != 'STALE_HOST_HANDLE' && mounted && session == null) {
        setState(() => note = '断开未确认，请关闭项目工具并核对状态。');
      }
    }
  }

  void release(String handle, {bool keepReference = false}) {
    agentLoop?.stop();
    agentLoop = null;
    advanceEpoch();
    timer?.cancel();
    expiry?.cancel();
    if (!keepReference) {
      recoveryTimeout?.cancel();
      recoverable = null;
    }
    restored = null;
    final prev = session;
    session = null;
    staged = null;
    opening = null;
    suggestionNote = null;
    linkedProject = null;
    diagnosis = null;
    diagnosisObjective = null;
    diagnosing = pauseDiagnosis = false;
    repairTask = null;
    pauseRepair = false;
    remoteOpen = false;
    autoRoles = pauseAfterRole = false;
    plan = null;
    attemptedRevision = null;
    syncFailures = 0;
    deleting = false;
    budget = 6;
    result = null;
    sourceRetry = null;
    busy = null;
    note = null;
    confirming = false;
    reviewed.clear();
    for (final c in [code, goal, deviceGoal, declarations, scopeTests]) {
      c.clear();
    }
    if (prev != null) unawaited(close(handle, prev.id));
  }

  Future<ProjectDraft?> readSaved(ProjectInputRef ref, int ticket) async {
    final room = await studio.openStudioSession(
      handle: widget.handle,
      id: ref.session.id,
    );
    if (!live(ticket) ||
        away ||
        (id: room.head.id, revision: room.head.revision) != ref.session) {
      return null;
    }
    final input = projectInputFor(ref.project, room, room.draft);
    if (input == null ||
        (input.origin != null) != ref.question ||
        !validProjectInput(input.text)) {
      return null;
    }
    final ProjectDraft candidate = (
      handle: widget.handle,
      workspace: workspace,
      project: ref.project,
      revision: ref.revision,
      text: input.text,
      origin: input.origin,
      checkpoint: null,
      assistantAttempt: null,
      repairReview: null,
      tests: const [],
    );
    return widget.savedInput?.call(candidate) == ref ? candidate : null;
  }

  Future<void> restoreInput() async {
    final ref = recoverable;
    if (ref == null || away || session != null || busy != null) return;
    final ticket = advanceEpoch();
    setState(() {
      busy = '正在核对原会话与项目授权';
      note = null;
    });
    ProjectDraft? candidate;
    try {
      final active = await inspectProjectActivity(
        handle: widget.handle,
        project: ref.project,
        revision: ref.revision,
        scope: scope,
      );
      if (active == null && live(ticket) && recoverable == ref) {
        candidate = await readSaved(ref, ticket);
      }
    } on BridgeError {
      // A stale session, revoked scope or changed project cannot be restored.
    } finally {
      if (live(ticket)) {
        setState(() {
          if (candidate != null && recoverable == ref && !away) {
            staged = candidate;
            restored = ref;
            note = '已从原会话重新带入需求。测试范围和写入需重新确认。';
          } else {
            note = '无法核对原会话或项目授权，请返回会话重新选择需求。';
          }
          recoveryTimeout?.cancel();
          recoverable = null;
          busy = null;
        });
      }
    }
  }

  Future<void> openProjectTools() async {
    if (away || busy != null || session != null) return;
    final ticket = epoch;
    setState(() {
      busy = '正在核对项目工具';
      note = null;
    });
    String? message;
    try {
      const platform = MethodChannel('orange_agent/platform');
      final result = await platform.invokeMapMethod<String, String>(
        'openProjectTools',
      );
      message = switch (result?['state']) {
        'opened' => '在终端输入 d 并选择同一项目目录，再核对配对码。',
        'declined' => '没有打开工具。请将本版完整工具包解压到个人可写的本机目录，核对后再试。',
        null => null,
        _ => '系统没有打开启动器。请在 Finder 核对已下载的项目工具。',
      };
    } catch (_) {
      message = '无法打开项目工具。可以手动打开 Orange-Project.command。';
    }
    if (live(ticket)) {
      setState(() {
        busy = null;
        note = message;
      });
    }
  }

  Future<void> pastePairing() async {
    if (away || busy != null || session != null) return;
    final ticket = epoch, prior = code.text;
    try {
      final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text
          ?.trim();
      if (!live(ticket) ||
          busy != null ||
          prior != code.text ||
          session != null) {
        return;
      }
      if (text == null ||
          !RegExp(r'^OA1-\d{4,5}-[0-9a-f]{48}$').hasMatch(text)) {
        setState(() => note = '剪贴板里没有完整的项目配对码。请复制以 OA1- 开头的一行。');
        return;
      }
      code.text = text;
      await pair();
    } on PlatformException {
      if (live(ticket)) setState(() => note = '无法读取剪贴板，请手动输入配对码。');
    }
  }

  Future<void> pair() async {
    if (busy != null || away || session != null) return;
    recoveryTimeout?.cancel();
    recoverable = null;
    final value = code.text.trim(),
        handle = widget.handle,
        ticket = advanceEpoch();
    code.clear();
    setState(() {
      busy = '正在核对目录与配对码';
      note = null;
    });
    try {
      final connection = await pairProjectDesk(
        handle: handle,
        scope: scope,
        code: value,
      );
      if (!live(ticket)) {
        await close(handle, connection.id);
        return;
      }
      session = connection;
      final link = opening;
      final active = await command('load', expected: link?.checkpoint);
      if (!live(ticket)) return;
      if (link != null) {
        // A successful pairing does not imply the selected project is still bound.
        final linked = await inspectProjectActivity(
          handle: handle,
          project: link.project,
          revision: link.revision,
          scope: scope,
        );
        if (!live(ticket)) return;
        if (active?.taskId != link.checkpoint?.id ||
            linked?.taskId != active?.taskId ||
            linked?.revision != active?.revision) {
          release(handle);
          setState(() => note = '任务已变化，请回到项目刷新进度后重新配对。');
          return;
        }
        linkedProject = link.project;
        opening = null;
        if (link.repairReview case final review?) {
          await studio.bindStudioRepairV2(
            handle: handle,
            scope: review.scope,
            workspace: scope,
            desk: connection.id,
            expected: review.digest,
          );
          if (!live(ticket)) return;
          final checked = await issue('review');
          if (!live(ticket)) return;
          final saved = await studio.studioDeliveries(
            handle: handle,
            scope: review.scope,
          );
          if (!live(ticket)) return;
          if (!saved.any(
            (r) =>
                r.kind == 'repair' &&
                r.state == checked.phase &&
                r.digest == review.digest,
          )) {
            throw StateError('review changed');
          }
          setState(() {
            result = checked;
            reviewed.clear();
            confirming = false;
            note = '已核对原工程差异。未重跑测试或写入文件。';
          });
          monitor(ticket, checked.fingerprint);
          return;
        }
      }
      final request = staged;
      staged = null;
      if (request != null) {
        if (active != null) {
          release(handle);
          setState(() => note = '已有编程目标，未覆盖。请回到项目刷新进度。');
          return;
        }
        if (goal.text.isNotEmpty) {
          note = '未填入需求，请检查编程模型和已有输入。';
        } else {
          final ref = restored;
          restored = null;
          final current = ref != null
              ? (await readSaved(ref, ticket))?.text == request.text
              : await projectInputCurrent(handle, request.project, (
                  text: request.text,
                  origin: request.origin,
                ));
          if (!live(ticket)) return;
          if (!current) {
            release(handle);
            setState(() => note = '原会话已变化，暂存需求已清除。请重新核对。');
            return;
          }
          final existing = await inspectProjectActivity(
            handle: handle,
            project: request.project,
            revision: request.revision,
            scope: scope,
          );
          if (!live(ticket)) return;
          if (existing == null) {
            final original = widget.savedInput?.call(request);
            if (original != null) {
              await studio.bindStudioRepairV2(
                handle: handle,
                workspace: scope,
                desk: connection.id,
                attempt: request.assistantAttempt,
                scope: studio.StudioToolScope(
                  projectId: original.project,
                  projectRevision: original.revision,
                  sessionId: original.session.id,
                  sessionRevision: original.session.revision,
                ),
              );
              if (!live(ticket)) return;
              if (request.tests.isEmpty) {
                final progress = await projectDiagnosis(
                  handle: handle,
                  scope: scope,
                  session: connection.id,
                  action: 'inspect',
                  expected: '',
                  reviewed: '',
                  patch: '',
                );
                if (!live(ticket)) return;
                diagnosis = progress;
                diagnosisObjective = request.text;
              }
            }
            linkedProject = request.project;
            goal.text = request.text;
            deviceGoal.text = request.text;
            note = null;
            if (request.tests.isNotEmpty) {
              final fresh = await studio.suggestStudioTests(
                handle: handle,
                projectId: request.project,
                scope: scope,
              );
              if (!live(ticket)) return;
              if (fresh.isEmpty ||
                  fresh.join('\n') != request.tests.join('\n')) {
                release(handle);
                setState(() => note = '推荐的测试范围已变化，请重新定位。');
                return;
              }
              scopeTests.text = fresh.join('\n');
              setState(() => busy = null);
              await run('check_set');
              return;
            }
          } else {
            release(handle);
            setState(() => note = '编程目标已变化，请重新连接。');
            return;
          }
        }
      }
      setState(() => plan = active);
      if (active != null) watchPlan(ticket);
    } catch (failure) {
      if (live(ticket)) {
        setState(() {
          release(handle);
          note =
              failure is BridgeError &&
                  const {
                    'PROJECT_CHANGED',
                    'DESK_EMPTY',
                    'DESK_RECOVERY',
                  }.contains(failure.code)
              ? '未找到匹配的工程记录或文件已变化。未展示差异或重新执行，请核对原工程。'
              : failure is BridgeError && failure.code == 'PROJECT_GOAL_CHANGED'
              ? '任务已变化，请回到项目刷新进度后重新配对。'
              : '配对或加载目标失败。请检查目录和本地存储，在原终端输入 r 生成新码。';
        });
      }
    } finally {
      if (live(ticket)) setState(() => busy = null);
    }
  }

  Future<ProjectGoalView?> command(
    String action, {
    ProjectCheckpoint? expected,
  }) => projectGoalV2(
    handle: widget.handle,
    expectedTaskId: expected?.id,
    command: ProjectGoalCommand(
      scope: scope,
      session: session!.id,
      action: action,
      revision: expected?.revision ?? plan?.revision ?? '',
      objective: action == 'create' ? goal.text.trim() : '',
      declarations: action == 'create' ? declarations.text.trim() : '',
      budget: action == 'create' ? budget : 0,
      checked:
          action.startsWith('role_') &&
              !const {'role_draft', 'role_reset'}.contains(action)
          ? (plan?.assessment?.confirmation ?? '')
          : (result?.fingerprint ?? ''),
    ),
  );

  Future<void> remote() async {
    final g = plan;
    if (g == null ||
        busy != null ||
        confirming ||
        g.paused ||
        session?.language != 'rust') {
      return;
    }
    final ticket = advanceEpoch();
    timer?.cancel();
    expiry?.cancel();
    setState(() {
      busy = '正在核对已配对设备';
      note = null;
      reviewed.clear();
    });
    try {
      final devices = (await node.listOwnedDevices(handle: widget.handle))
          .where((d) => d.state == 'ready')
          .toList();
      if (!mounted || !live(ticket)) return;
      setState(() {
        remoteOpen = true;
        busy = '正在核对 Linux 复测';
      });
      final task = g.remote;
      final bound =
          task != null &&
          !const {'unavailable', 'expired', 'deleted'}.contains(task.state);
      node.OwnedDevice? selected;
      if (bound) {
        selected = devices
            .where((d) => d.peer == task.peer && d.device == task.device)
            .firstOrNull;
      } else if (devices.isNotEmpty) {
        selected = await showDialog<node.OwnedDevice>(
          context: context,
          builder: (ctx) {
            devicePicker = ModalRoute.of<node.OwnedDevice>(ctx);
            return SimpleDialog(
              title: const Text('选择自有 Linux 设备'),
              children: [
                const Padding(
                  padding: EdgeInsets.all(16),
                  child: Text('选择设备只会生成本机预览。批准上传后，此目标必须通过远端复测才能验收。'),
                ),
                for (final d in devices)
                  SimpleDialogOption(
                    key: ValueKey('plan-device-${d.peer}'),
                    onPressed: () => Navigator.pop(ctx, d),
                    child: Text('${d.endpoint}\n设备指纹  ${d.device}'),
                  ),
                SimpleDialogOption(
                  onPressed: () => Navigator.pop(ctx),
                  child: const Text('取消'),
                ),
              ],
            );
          },
        );
        devicePicker = null;
      }
      if (!mounted || !live(ticket)) return;
      if (selected != null) {
        await showDialog<void>(
          context: context,
          barrierDismissible: false,
          builder: (_) => VirtualProjectDialog(
            handle: widget.handle,
            device: selected!,
            folders: [workspace],
            goalRevision: g.revision,
            goalTask: bound ? task.id : null,
          ),
        );
      } else if (devices.isEmpty || bound) {
        note = '设备不可用。请先在“自有设备推理”中配对并开启隔离工作区。';
      }
      if (!live(ticket)) return;
      final fresh = await command('load');
      if (!live(ticket)) return;
      if (fresh == null) throw StateError('missing goal');
      if (result case final r?) {
        await issue('validate', hash: r.fingerprint);
        if (!live(ticket)) return;
        monitor(ticket, r.fingerprint);
      } else {
        watchPlan(ticket);
      }
      setState(() => plan = fresh);
    } catch (_) {
      if (live(ticket)) {
        setState(() {
          release(widget.handle);
          note = '远程操作未确认，请重新配对后按原任务核对。';
        });
      }
    } finally {
      if (live(ticket)) {
        setState(() {
          busy = null;
          remoteOpen = false;
        });
      }
    }
  }

  Duration wakeDelay(int normal) {
    final schedule = plan?.schedule;
    if (schedule?.state == 'due' &&
        !confirming &&
        !deleting &&
        attemptedRevision != plan?.revision) {
      return const Duration(milliseconds: 350);
    }
    if (schedule?.state == 'waiting') return const Duration(seconds: 2);
    if (schedule?.state == 'syncing' && syncFailures < 3) {
      return Duration(seconds: 3 << syncFailures);
    }
    return Duration(seconds: normal);
  }

  bool advanceDue(int ticket) {
    final g = plan, schedule = g?.schedule;
    if (!live(ticket) ||
        g == null ||
        g.paused ||
        g.pending != null ||
        busy != null ||
        confirming ||
        deleting ||
        remoteOpen ||
        session == null ||
        schedule == null ||
        ModalRoute.of(context)?.isCurrent == false ||
        !TickerMode.valuesOf(context).enabled) {
      return false;
    }
    if (schedule.state == 'syncing' &&
        schedule.next == 'sync' &&
        syncFailures < 3) {
      unawaited(syncRemote(ticket, g, schedule));
      return true;
    }
    if (attemptedRevision == g.revision ||
        schedule.state != 'due' ||
        !const {'generate', 'verify', 'review'}.contains(schedule.next)) {
      return false;
    }
    attemptedRevision = g.revision;
    unawaited(run('scheduled'));
    return true;
  }

  Future<void> syncRemote(
    int ticket,
    ProjectGoalView g,
    ProjectScheduleView schedule,
  ) async {
    try {
      final current = await syncProjectSchedule(
        handle: widget.handle,
        scope: scope,
        session: session!.id,
        revision: g.revision,
        confirmation: schedule.confirmation,
      );
      if (!live(ticket)) return;
      if (current.revision != g.revision ||
          current.remote?.id != g.remote?.id) {
        throw StateError('remote identity changed');
      }
      setState(() {
        syncFailures = 0;
        plan = current;
        note = null;
      });
    } catch (e) {
      if (!live(ticket)) return;
      if (e is! BridgeError || e.code != 'OWNED_UNCONFIRMED') {
        setState(() {
          release(widget.handle);
          note = '无法核对项目、配对或远端任务，已停止同步并隐藏结果。请重新授权后核对。';
        });
        return;
      }
      setState(() {
        syncFailures++;
        note = syncFailures >= 3
            ? '连续 3 次未能查询，已暂停同步。原任务可能仍在执行。'
            : '暂时无法连接设备，将再次查询原任务。';
      });
    }
    if (live(ticket)) {
      if (result case final r?) {
        monitor(ticket, r.fingerprint);
      } else {
        watchPlan(ticket);
      }
    }
  }

  Future<void> schedule(
    String action,
    int delay,
    bool review,
    bool linux,
  ) async {
    final g = plan;
    if (g == null ||
        busy != null ||
        session == null ||
        confirming ||
        deleting) {
      return;
    }
    final ticket = advanceEpoch();
    timer?.cancel();
    setState(() {
      busy = '正在核对调度计划';
      reviewed.clear();
      note = null;
    });
    try {
      final updated = await configureProjectSchedule(
        handle: widget.handle,
        command: ProjectScheduleCommand(
          scope: scope,
          session: session!.id,
          revision: g.revision,
          action: action,
          delaySeconds: delay,
          includeReview: review,
          requireLinux: linux,
          confirmation: g.schedule?.confirmation ?? '',
        ),
      );
      if (!live(ticket)) return;
      setState(() {
        plan = updated;
        syncFailures = 0;
      });
      if (result case final r?) {
        monitor(ticket, r.fingerprint);
      } else {
        watchPlan(ticket);
      }
    } catch (_) {
      if (!live(ticket)) return;
      setState(() {
        release(widget.handle);
        note = '计划未确认，已断开。重新配对核对进度后再继续。';
      });
    } finally {
      if (live(ticket)) setState(() => busy = null);
    }
  }

  void watchPlan(int ticket) {
    timer?.cancel();
    timer = Timer(wakeDelay(5), () async {
      if (!live(ticket)) return;
      try {
        final current = await command('load');
        if (!live(ticket)) return;
        if (current == null || current.revision != plan?.revision) {
          setState(() {
            release(widget.handle);
            note = '目标已变化，请重新配对核对。';
          });
        } else {
          if (current.remote != plan?.remote ||
              current.schedule != plan?.schedule) {
            setState(() => plan = current);
          }
          if (advanceDue(ticket)) return;
          watchPlan(ticket);
        }
      } catch (_) {
        if (live(ticket)) setState(() => release(widget.handle));
      }
    });
  }

  Future<void> roles(bool continuous) async {
    final r = result;
    if (r == null || r.phase != 'applied') return;
    final ticket = advanceEpoch();
    timer?.cancel();
    expiry?.cancel();
    autoRoles = continuous;
    pauseAfterRole = false;
    reviewed.clear();
    try {
      for (var i = 0; i < 3; i++) {
        final g = plan!, a = g.assessment!;
        if (!live(ticket) || a.state != 'active' || g.paused) break;
        final next = a.steps
            .where((v) => v.state == 'ready' || v.state == 'repair')
            .firstOrNull;
        if (next == null) break;
        setState(() {
          busy = '只读审阅 · ${roleTitle(next.slot)}';
          note = null;
        });
        final current = await advanceProjectReview(
          handle: widget.handle,
          session: session!.id,
          scope: scope,
          revision: g.revision,
          confirmation: a.confirmation,
        );
        if (!live(ticket)) return;
        plan = current;
        final board = current.assessment!;
        if (pauseAfterRole && board.state == 'active') {
          final paused = await command('pause');
          if (!live(ticket)) return;
          plan = paused;
          result = null;
          watchPlan(ticket);
          return;
        }
        if (!continuous ||
            board.state != 'active' ||
            board.steps.any((s) => s.state == 'failed')) {
          break;
        }
      }
      if (live(ticket)) monitor(ticket, r.fingerprint);
    } catch (e) {
      if (live(ticket) &&
          e is BridgeError &&
          e.code.startsWith('DESK_MODEL_')) {
        try {
          final value = await command('load');
          if (!live(ticket)) return;
          if (value?.modelIssue != null) {
            setState(() => plan = value);
            monitor(ticket, r.fingerprint);
            return;
          }
        } catch (_) {
          if (!live(ticket)) return;
        }
      }
      if (live(ticket)) {
        setState(() {
          release(widget.handle);
          note = e is BridgeError && e.code == 'PROJECT_GOAL_BUDGET'
              ? '调用额度不足。未自动追加。'
              : '执行状态未确认。重新配对后核对目标，未自动重试。';
        });
      }
    } finally {
      if (live(ticket)) {
        setState(() {
          busy = null;
          autoRoles = pauseAfterRole = false;
        });
      }
    }
  }

  Future<void> control(String action, {String? resolution}) async {
    if (busy != null || session == null || confirming) return;
    if (action == 'role_draft' && result?.phase != 'applied') {
      await run('review');
      if (!mounted ||
          session == null ||
          result?.phase != 'applied' ||
          busy != null) {
        return;
      }
    }
    if (action == 'role_step' || action == 'role_run') {
      await roles(action == 'role_run');
      return;
    }
    if (action == 'create' &&
        (goal.text.trim().isEmpty ||
            utf8.encode(goal.text.trim()).length > 800)) {
      setState(() => note = '请先填写编程需求，最多 800 个 UTF-8 字节。');
      return;
    }
    final ticket = advanceEpoch();
    timer?.cancel();
    setState(() {
      busy = '正在保存目标进度';
      note = null;
      deleting = false;
      reviewed.clear();
    });
    try {
      final saved = action == 'issue_ack'
          ? await acknowledgeProjectIssue(
              handle: widget.handle,
              scope: scope,
              session: session!.id,
              revision: plan!.revision,
              issue: plan!.modelIssue!.id,
            )
          : action == 'role_flag' || action == 'role_resolve'
          ? await recordReviewConflict(
              handle: widget.handle,
              scope: scope,
              session: session!.id,
              revision: plan!.revision,
              confirmation: plan!.assessment!.confirmation,
              resolution: resolution,
            )
          : await command(action);
      if (!live(ticket)) return;
      setState(() {
        plan = saved;
        if (action != 'accept' &&
            action != 'issue_ack' &&
            !action.startsWith('role_')) {
          result = null;
        }
        if (action == 'delete' || action == 'create') {
          goal.clear();
          declarations.clear();
        }
      });
      if (saved != null) {
        if (result case final r?) {
          monitor(ticket, r.fingerprint);
        } else {
          watchPlan(ticket);
        }
      }
    } catch (_) {
      if (live(ticket)) {
        setState(() {
          release(widget.handle);
          note = '未确认目标变更。请检查输入、文件与权限，重新配对核对。';
        });
      }
    } finally {
      if (live(ticket)) setState(() => busy = null);
    }
  }

  Future<ProjectReportView> issue(
    String op, {
    String hash = '',
    String? patch,
  }) {
    final coding = op == 'code' || op == 'create',
        write = op == 'apply' || op == 'rollback';
    return runProjectDesk(
      handle: widget.handle,
      request: ProjectDeskRequest(
        goalRevision: plan?.revision,
        scope: scope,
        session: session!.id,
        operation: op,
        reviewed: hash,
        goal: op == 'check_set'
            ? scopeTests.text.trim()
            : coding
            ? goal.text.trim()
            : '',
        declarations: op == 'patch_set' || op == 'patch_sources'
            ? patch!
            : op == 'create'
            ? declarations.text.trim()
            : '',
        editingToken: write ? edit : null,
        creationToken: write ? create : null,
      ),
    );
  }

  void monitor(int ticket, String hash) {
    timer?.cancel();
    timer = Timer(wakeDelay(4), () async {
      if (!live(ticket)) return;
      try {
        await issue('validate', hash: hash);
        if (!live(ticket)) return;
        if (plan != null) {
          final fresh = await command('load');
          if (!live(ticket)) return;
          if (fresh == null || fresh.revision != plan?.revision) {
            throw StateError('goal changed');
          }
          if (fresh.remote != plan?.remote ||
              fresh.schedule != plan?.schedule ||
              fresh.assessment?.state != plan?.assessment?.state) {
            setState(() => plan = fresh);
          }
          if (advanceDue(ticket)) return;
        }
        if (live(ticket)) monitor(ticket, hash);
      } catch (_) {
        if (live(ticket)) {
          setState(() {
            release(widget.handle);
            note = '权限或项目已变化，已隐藏结果并断开。';
          });
        }
      }
    });
  }

  Future<void> resolveRepair(ProjectRepairRequest request, String task) async {
    if (busy != null ||
        session?.id != request.session ||
        result?.fingerprint != request.reviewed ||
        confirming) {
      return;
    }
    final ticket = advanceEpoch();
    timer?.cancel();
    setState(() {
      note = null;
      repairTask = task;
      pauseRepair = false;
      busy = '9B 分析失败原因 · 等待原任务，随后在本机隔离复测';
      reviewed.clear();
    });
    try {
      for (var i = 0; i < 80 && live(ticket); i++) {
        if (pauseRepair) {
          setState(() => note = '已暂停本机查询。设备可能仍在执行，继续时只查询原任务。');
          return;
        }
        final report = await resolveProjectRepair(
          handle: widget.handle,
          request: request,
          task: task,
        );
        if (!live(ticket)) return;
        if (report != null) {
          setState(() {
            result = report;
            sourceRetry = null;
            if (report.phase == 'unresolved') {
              note = '设备建议未通过本机复测。原件未改动，可补充需求或手动修订。';
            }
          });
          return;
        }
        await Future<void>.delayed(const Duration(seconds: 2));
      }
      if (live(ticket)) setState(() => note = '结果仍未确认。可继续查询原任务，未重发。');
    } catch (e) {
      if (!live(ticket)) return;
      setState(() {
        note = switch (e is BridgeError ? e.code : '') {
          'REPAIR_INVALID' => '9B 返回的修改不符合所选行限制，原件未变。',
          'REPAIR_OUTPUT_FORMAT' => '设备没有按预览要求返回修订列表，未执行代码。请核对任务结果。',
          'REPAIR_OUTPUT_ID' => '建议中有遗漏、重复或超出预览范围的编号，未执行代码。',
          'REPAIR_OUTPUT_EXPRESSION' => '建议不符合该编号允许的参数、表达式或类型范围，未执行代码。',
          'REPAIR_DEVICE_FAILED' => '设备未完成推理，请检查设备任务。原件未变。',
          'STUDIO_ENGINE_CHANGED' ||
          'CODEX_UNAVAILABLE' => '请恢复原来核对过的 Codex 后查询同一任务，未重新发送。',
          'PROJECT_CHANGED' => '测试范围或权限已变化，请重新运行测试。',
          _ => '暂时无法核对结果，请查询原任务或重新验证本机测试。未重发。',
        };
      });
    } finally {
      if (live(ticket)) {
        setState(() {
          repairTask = null;
          pauseRepair = false;
          busy = null;
        });
        monitor(ticket, result!.fingerprint);
      }
    }
  }

  Future<void> runAgent(CodexRepairPlan approved) async {
    final initial = result, project = linkedProject, link = session;
    final peer = approved.devicePeer;
    if (project == null ||
        link == null ||
        initial == null ||
        (peer != null &&
            (!canCheckDeviceBatch(approved) ||
                checkedDeviceBatch?.revision == approved.revision)) ||
        !_scoped(initial) ||
        busy != null ||
        confirming ||
        plan != null) {
      return;
    }
    var lastReport = initial;
    final git = comparison;
    final ticket = advanceEpoch();
    timer?.cancel();
    expiry?.cancel();
    final loop = CodexRepairLoop(
      gateway: ChatGateway(widget.handle),
      plan: approved,
      git: git,
      task: ProjectRepairRequest(
        scope: scope,
        project: project,
        session: link.id,
        reviewed: initial.fingerprint,
        objective: '',
      ),
      status: (s) {
        if (live(ticket)) {
          setState(() {
            agentTrace.add(s);
            busy = s;
          });
        }
      },
      onReport: (report) {
        if (!live(ticket)) return;
        lastReport = report;
        agentTrace.add(
          report.phase == 'proposed'
              ? '复测结果 · ${report.recheckedPassed} 通过，${report.recheckedFailed} 失败'
              : '复测未通过，原始文件未写入',
        );
      },
    );
    setState(() {
      if (git != null) agentTrace.add('Git · 每步核对 HEAD 与当前文件差异');
      agentTrace.add(
        peer == null
            ? '本机工具 · 读取获准片段、MCP 搜索、隔离编译与测试。没有写入权限。'
            : '本机工具 · 核对已确认的设备候选并隔离复测。无新增模型请求或原件写入。',
      );
      reviewed.clear();
      confirming = false;
      agentLoop = loop;
      result = null;
      note = null;
      busy = peer == null ? '正在核对授权、模型和剩余预算' : '正在核对配对记录、候选和文件版本';
    });
    try {
      final verified = await loop.run();
      if (!live(ticket)) return;
      setState(() {
        result = verified;
        if (peer != null && verified.phase == 'unresolved') {
          checkedDeviceBatch = (
            peer: peer,
            revision: approved.revision,
            report: verified.fingerprint,
          );
        }
        note = verified.phase == 'proposed'
            ? '已隔离复测 ${loop.runs} 次，调用 ${loop.plan.used}/${loop.plan.budget} 次。请审阅差异，原件尚未写入。'
            : '复测仍有失败。请核对测试与本机草稿，未写入原件。';
      });
      monitor(ticket, verified.fingerprint);
    } catch (e) {
      if (!live(ticket)) return;
      // Only restore a previously displayed read-only report after the
      // native host has rechecked the same live session and file snapshot.
      try {
        final fresh = await issue('validate', hash: lastReport.fingerprint);
        if (!live(ticket)) return;
        if (fresh.fingerprint == lastReport.fingerprint &&
            const {'checked', 'unresolved'}.contains(fresh.phase)) {
          setState(() => result = fresh);
          monitor(ticket, fresh.fingerprint);
        }
      } catch (_) {
        // Stale or interrupted sessions must be re-opened explicitly.
      }
      if (live(ticket)) {
        setState(
          () => note = result == null ? '无法确认项目状态，请重新核对目录和测试。' : repairStop(e),
        );
      }
    } finally {
      if (live(ticket)) {
        setState(() {
          agentLoop = null;
          busy = null;
        });
      }
    }
  }

  Future<void> run(String op, {String? patch}) async {
    if (session == null || busy != null) return;
    final write = op == 'apply' || op == 'rollback';
    final scheduled = op == 'scheduled' ? plan?.schedule : null;
    final r = result;
    if (op == 'repair' &&
        (r == null ||
            r.phase != 'checked' ||
            r.failed == 0 ||
            !_sourceRepair(r) ||
            plan != null)) {
      return;
    }
    if (op == 'patch_sources' &&
        (!_sourceRepair(r) || patch == null || plan != null)) {
      return;
    }
    if (op == 'patch_set' && (!_scoped(r) || patch == null || r!.failed == 0)) {
      return;
    }
    if (op == 'check_set') {
      final names = const LineSplitter().convert(scopeTests.text.trim());
      if (names.isEmpty ||
          names.length > 8 ||
          names.toSet().length != names.length ||
          names.any(
            (p) =>
                !p.endsWith('_test.dart') ||
                p.split('/').any((s) => s.isEmpty || s.startsWith('.')),
          )) {
        setState(() => note = '请逐行填写 1–8 个项目内的 Flutter 测试路径。');
        return;
      }
    }
    if (write && (!confirming || r == null || !ready(r))) return;
    if ((op == 'code' || op == 'create') &&
        (goal.text.trim().isEmpty ||
            utf8.encode(goal.text.trim()).length > 800)) {
      setState(() => note = '请填写单行需求，最多 800 个 UTF-8 字节。');
      return;
    }
    final ticket = advanceEpoch();
    timer?.cancel();
    expiry?.cancel();
    setState(() {
      sourceRetry = null;
      busy = switch (scheduled?.next ?? op) {
        'check' || 'check_set' => '正在隔离副本中编译和测试',
        'patch_set' => '正在核对原失败并复测局部补丁',
        'patch_sources' => '正在隔离副本中复测选定修改，测试清单保持不变',
        'repair' => '正在隔离副本中核对单文件和跨文件修改，运行原测试',
        'verify' => '正在独立复测并对照原测试清单',
        'review' => '正在核对本机记录与项目文件',
        'apply' => '正在复测候选、逐文件写入并复核',
        'rollback' => '正在核对原件、回滚并复测',
        _ => '正在分析失败、生成候选并独立复测',
      };
      result = null;
      note = null;
      reviewed.clear();
      confirming = false;
    });
    try {
      final next = await issue(
        op,
        hash:
            write ||
                op == 'patch_set' ||
                op == 'patch_sources' ||
                op == 'repair'
            ? r!.fingerprint
            : scheduled?.confirmation ?? '',
        patch: patch,
      );
      if (!live(ticket)) return;
      final saved = plan == null ? null : await command('load');
      if (!live(ticket)) return;
      setState(() {
        plan = saved;
        result = next;
        if (op == 'patch_sources' && next.phase == 'unresolved') {
          sourceRetry = patch;
          note = '修改未通过原测试。已保留本次草稿，可调整后再验证。';
        }
      });
      if (op == 'apply' &&
          saved?.stage == 'verify' &&
          saved?.schedule == null) {
        setState(() => busy = null);
        await run('verify');
        return;
      }
      monitor(ticket, next.fingerprint);
    } catch (e) {
      if (!live(ticket)) return;
      final reason = e is BridgeError ? e.code : 'DESK_DISCONNECTED';
      if (reason == 'DESK_PATCH_INVALID' &&
          op == 'patch_sources' &&
          r != null) {
        try {
          final fresh = await issue('validate', hash: r.fingerprint);
          if (!live(ticket)) return;
          setState(() {
            result = fresh;
            sourceRetry = patch;
          });
          monitor(ticket, fresh.fingerprint);
        } catch (_) {
          if (!live(ticket)) return;
          setState(() => note = '补丁或原始检查已失效，请先重新运行测试。');
          return;
        }
      }
      if (plan != null && reason != 'DESK_DISCONNECTED') {
        try {
          final saved = await command('load');
          if (!live(ticket)) return;
          setState(() => plan = saved);
          if (saved != null) watchPlan(ticket);
        } catch (_) {
          if (live(ticket)) setState(() => release(widget.handle));
          return;
        }
      }
      setState(() {
        if (reason == 'DESK_DISCONNECTED' || reason.startsWith('WORKSPACE_')) {
          release(widget.handle);
        }
        note = reason.startsWith('DESK_MODEL_')
            ? (plan?.modelIssue == null ? _modelMessage(reason) : null)
            : switch (reason) {
                'PROJECT_GOAL_BUDGET' => '模型调用已达上限，未写入项目。',
                'PROJECT_SCHEDULE_REQUIRED' ||
                'PROJECT_SCHEDULE_NOT_DUE' => '当前步骤由调度计划控制，请先核对时间与授权。',
                'PROJECT_GOAL_PENDING' => '上次操作尚未确认，请先核对记录。',
                'PROJECT_GOAL_CHANGED' => '目标或测试清单已变化，请核对项目记录。',
                'DESK_GREEN' => '当前测试均通过。请先补充能验证新需求的失败测试。',
                'DESK_EMPTY' => '当前目录没有待处理的提案或已写入记录。',
                'DESK_NEED_EDIT' || 'DESK_NEED_CREATE' => '请在工作区重新授权对应的文件操作。',
                'DESK_BUSY' => '此项目有任务运行中，请稍后核对记录。',
                'DESK_INVALID' => '输入或审批已失效，请核对需求和最新提案。',
                'DESK_PATCH_INVALID' => '请核对原文是否唯一，并保留测试、清单和导入。未写入源码。',
                'DESK_TYPESCRIPT' =>
                  '未找到或无法核对离线 TypeScript 工具链。请使用本版完整项目工具包。未运行项目测试。',
                'DESK_FLUTTER_SDK' => '本机 Flutter 工具链或离线依赖与锁文件不匹配。',
                'DESK_SCOPE_GOAL' => '局部补丁请先使用独立复测与逐文件审批。',
                'DESK_TASK_FAILED'
                    when op == 'check_set' || op == 'patch_set' =>
                  '局部测试未完成。请检查测试入口、依赖和编译结果，未写入源码。',
                'DESK_RECOVERY' => '请先在项目工具中选择操作 3，处理上次写入记录。',
                'PROJECT_CHANGED' => '项目或记录已变化，已停止。请重新核对。',
                _ =>
                  write
                      ? '写入结果未确认。请先查看本机记录或工具操作 3，切勿重复提交。'
                      : '未能确认任务结果。请检查项目工具和目录权限，必要时重新配对。',
              };
      });
    } finally {
      if (live(ticket)) setState(() => busy = null);
    }
  }

  List<String> sections(ProjectReportView r) => chunks(r.diff);
  List<String> chunks(String patch) => patch
      .split(RegExp(r'(?=^diff --git )', multiLine: true))
      .where((v) => v.isNotEmpty)
      .toList();
  String? path(String section) =>
      RegExp(r'^diff --git a/[^ ]+ b/new/([^\n]+)\n')
          .firstMatch(section)
          ?.group(1);
  bool ready(ProjectReportView r) {
    final chunks = sections(r);
    return edit != null &&
        (r.coding?.created.isNotEmpty != true || create != null) &&
        chunks.isNotEmpty &&
        chunks.length == reviewed.length &&
        chunks.every((s) => reviewed.contains(path(s)));
  }

  void confirm() {
    expiry?.cancel();
    forgetGit();
    setState(() => confirming = true);
    expiry = Timer(const Duration(seconds: 60), () {
      if (mounted) {
        setState(() {
          confirming = false;
          reviewed.clear();
        });
      }
    });
  }

  String? nextPath(ProjectReportView r) =>
      sections(r)
          .map(path)
          .whereType<String>()
          .where((file) => !reviewed.contains(file))
          .firstOrNull;

  void locate(GlobalKey target) {
    final anchor = target.currentContext;
    if (anchor == null) return;
    Scrollable.ensureVisible(
      anchor,
      alignment: .2,
      duration: MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : const Duration(milliseconds: 220),
    );
  }

  Widget guidance(ProjectDeskView link) {
    final report = result;
    final phase = report?.phase;
    final writable = phase == 'proposed' || phase == 'applied';
    final undo = phase == 'applied';
    final next = writable ? nextPath(report!) : null;
    final count = writable ? sections(report!).length : 0;
    final missing =
        edit == null ||
        report?.coding?.created.isNotEmpty == true && create == null;
    final theme = Theme.of(context);
    final title = switch (phase) {
      null => '先运行原始测试',
      'checked' when report!.failed == 0 && report.passed > 0 => '现有测试全部通过',
      'checked' when !link.coder => '已取得原始结果',
      'checked' => '核对需求，生成候选修改',
      'proposed' => '逐文件核对候选修改',
      'applied' => '写入完成，已通过复测',
      'reverted' => '已恢复原件',
      _ => '查看诊断与未通过的测试',
    };
    final message = switch (phase) {
      null =>
        goal.text.isEmpty
            ? '在隔离副本中确认当前测试结果，不会改动原件。'
            : '编程需求已填入。运行测试后再决定是否生成修改。',
      'checked' when report!.failed == 0 && report.passed > 0 =>
        '先补充可复现问题的测试，再重新运行。',
      'checked' when _scoped(report) => '可让自有设备分析失败原因，或手动预览修改。',
      'checked' when report!.passed + report.failed == 0 =>
        '原项目未编译通过。可按诊断手动修订，编译并通过全部测试后才能核对写入。',
      'checked' when supportsTestRepair(link.language) =>
        '可自动尝试运算符修复，或手动修订多份源码。自动修复最多验证 24 个候选，所有修改先在临时副本中复测。',
      'checked' when !link.coder => '修复需要启用编程模型并重新配对。',
      'checked' => '可直接生成，也可先保存目标并设置模型调用上限。',
      'proposed' || 'applied' when missing => '需要在工作区授权文件操作。重新配对后可核对上次修改。',
      'proposed' when next != null => '写入前请展开每份差异并确认。原件尚未改动。',
      'applied' when next != null => '如需回滚，请重新核对每份差异并单独批准。',
      'proposed' ||
      'applied' => ready(report!) ? '核对完成。请检查目录并确认本次操作。' : '差异不完整，请重新核对项目。',
      'reverted' => '已重新测试原件，请核对恢复后的结果。',
      _ => '未写入项目。请检查下方结果，再决定是否修改需求。',
    };
    String summary(int passed, int failed) =>
        passed + failed == 0 ? '编译失败' : '通过 $passed / ${passed + failed}';
    return Card.filled(
      margin: const EdgeInsets.symmetric(vertical: 12),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              title,
              key: const ValueKey('desk-next-step'),
              style: theme.textTheme.titleMedium,
            ),
            if (report != null)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Wrap(
                  spacing: 18,
                  runSpacing: 4,
                  children: [
                    Text('原始测试 · ${summary(report.passed, report.failed)}'),
                    if (report.recheckedPassed != null &&
                        report.recheckedFailed != null)
                      Text(
                        '${phase == "reverted" ? "恢复后" : "复测"} · ${summary(report.recheckedPassed!, report.recheckedFailed!)}',
                      ),
                    if (writable)
                      Text(
                        '${undo ? "回滚" : "写入"}核对 · ${reviewed.length}/$count',
                      ),
                  ],
                ),
              ),
            Text(message),
            if (writable && (next != null || ready(report!)))
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  key: const ValueKey('desk-locate'),
                  onPressed: () =>
                      locate(next == null ? reviewButton : nextReview),
                  icon: const Icon(Icons.arrow_downward, size: 18),
                  label: Text(
                    next != null
                        ? '查看下一份差异 · $next'
                        : undo
                        ? '前往回滚确认'
                        : '前往写入确认',
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Future<void> inspectLocation(
    ProjectReportView? report,
    ProjectLocation location, {
    ProjectGitView? snapshot,
    String? expected,
  }) async {
    final project = linkedProject;
    final ticket = epoch;
    final link = session;
    if (busy != null ||
        confirming ||
        project == null ||
        link == null ||
        result != report ||
        (snapshot != null && comparison != snapshot)) {
      return;
    }
    final handle = widget.handle, access = scope;
    await showDialog<void>(
      context: context,
      builder: (_) => StudioSearchDialog(
        handle: handle,
        projectId: project,
        scope: access,
        location: location,
        expectedSha256:
            expected ??
            snapshot?.files.singleWhere((e) => e.path == location.path).sha256,
        authorized: () =>
            live(ticket) &&
            session == link &&
            linkedProject == project &&
            result == report &&
            (snapshot == null || comparison == snapshot) &&
            workspace.permissionActive,
      ),
    );
  }

  bool _openingAssertion = false;
  Future<void> inspectAssertion(
    ProjectReportView report,
    AssertionLocation failure,
  ) async {
    final ticket = epoch, link = session, project = linkedProject;
    bool current() =>
        live(ticket) &&
        session == link &&
        linkedProject == project &&
        result == report &&
        busy == null &&
        !confirming &&
        workspace.permissionActive;
    if (link == null ||
        project == null ||
        !current() ||
        _openingAssertion ||
        !report.paths.contains(failure.path)) {
      return;
    }
    _openingAssertion = true;
    final handle = widget.handle, access = scope;
    try {
      final file = await studio.studioAttachment(
        handle: handle,
        projectId: project,
        scope: access,
        path: failure.path,
      );
      if (!current()) return;
      final value = await studio.readStudioSource(
        handle: handle,
        projectId: project,
        scope: access,
        hit: studio.StudioMatch(
          path: failure.path,
          line: failure.line,
          sha256: file.sha256,
          excerpt: failure.path.endsWith('.dart') ? 'assert(' : 'assert_eq!',
          shortened: false,
        ),
      );
      if (!current()) return;
      final at = assertionSource(
        failure,
        const LineSplitter().convert(value.text).first,
      );
      if (at == null || file.sha256 != value.sha256) {
        throw StateError('changed');
      }
      // A correct excerpt alone cannot prove the rest of the snapshot.
      await issue('validate', hash: report.fingerprint);
      if (!current()) return;
      await inspectLocation(report, at, expected: file.sha256);
    } catch (_) {
      if (current()) {
        setState(() {
          reviewed.clear();
          note = '无法核对原始断言。请检查授权与当前源码，重新运行测试。';
        });
      }
    } finally {
      _openingAssertion = false;
    }
  }

  Future<void> compareHead({bool indexed = false}) async {
    final link = session;
    final project = linkedProject;
    if (indexed && project == null) return;
    if (link == null || busy != null || confirming) return;
    final ticket = advanceEpoch();
    timer?.cancel();
    setState(() {
      busy = '正在读取本机 Git HEAD';
      reviewed.clear();
    });
    try {
      if (indexed && project != null) {
        final diff = await inspectIndexedHead(
          handle: widget.handle,
          projectId: project,
          scope: scope,
          session: link.id,
        );
        if (!live(ticket)) return;
        setState(() => indexedChanges = diff);
        monitorGit(ticket, diff, 60);
        return;
      }
      final view = await inspectProjectHead(
        handle: widget.handle,
        scope: scope,
        session: link.id,
      );
      if (!live(ticket)) return;
      setState(() => comparison = view);
      monitorGit(ticket, view, 60);
    } catch (e) {
      if (!live(ticket)) return;
      setState(() {
        final code = e is BridgeError ? e.code : '';
        switch (code) {
          case 'DESK_INDEX_REQUIRED':
            gitError = '请先在“搜索项目源码”中选择语言查找符号，再比较索引范围。';
          case 'DESK_INDEX_PARTIAL':
            gitError = '索引范围过大或包含不支持的文件，请缩小范围后重新查找。';
          case 'DESK_GIT_LIMIT':
            gitError = '差异超过预览上限。请在本机 Git 工具中核对。';
          case 'DESK_GIT_UNAVAILABLE':
            gitError = '无法读取本机版本。请检查项目根目录的独立 .git、首次提交、源码范围和 Xcode。';
          case 'DESK_BUSY':
            gitError = '工具正在忙，请稍后比较。';
          default:
            release(widget.handle);
            note = '项目、权限或连接已变化，已隐藏结果。请重新配对。';
        }
      });
    } finally {
      if (live(ticket)) {
        setState(() => busy = null);
        if (result != null) {
          monitor(ticket, result!.fingerprint);
        } else if (plan != null) {
          watchPlan(ticket);
        }
      }
    }
  }

  void monitorGit(int ticket, Object view, int remaining) {
    bool current() =>
        live(ticket) && (comparison == view || indexedChanges == view);
    gitWatch = Timer(const Duration(seconds: 1), () async {
      if (!current()) return;
      if (remaining <= 1) {
        setState(forgetGit);
        return;
      }
      try {
        final active = await listWorkspaces(
          handle: widget.handle,
          includeRevoked: false,
        );
        if (!current()) return;
        if (active.contains(workspace)) {
          monitorGit(ticket, view, remaining - 1);
          return;
        }
      } catch (_) {
        if (!current()) return;
      }
      setState(() {
        release(widget.handle);
        note = '目录权限无法确认，已断开。';
      });
    });
  }

  Widget gitPanel() {
    final view = comparison;
    final indexed = indexedChanges;
    final parts = chunks(view?.patch ?? '');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            TextButton.icon(
              key: const ValueKey('desk-git'),
              onPressed: compareHead,
              icon: const Icon(Icons.difference_outlined),
              label: Text(view == null ? '只读比较 HEAD' : '重新比较 HEAD'),
            ),
            if (linkedProject != null)
              TextButton.icon(
                key: const ValueKey('desk-index-head'),
                onPressed: () => compareHead(indexed: true),
                icon: const Icon(Icons.account_tree_outlined),
                label: const Text('比较索引与 HEAD'),
              ),
            if (view != null || indexed != null)
              TextButton(
                onPressed: () => setState(forgetGit),
                child: const Text('隐藏差异'),
              ),
            const Text('仅在本机读取当前源码与清单的 Git 版本，不发送给模型。'),
          ],
        ),
        if (gitError != null) Text(gitError!),
        if (indexed != null) ...[
          Text(
            'HEAD ${indexed.head.substring(0, 12)} · 核对 ${indexed.checked} 个文件 · 修改 ${indexed.modified.length} · 新增 ${indexed.added.length}',
            key: const ValueKey('index-summary'),
          ),
          const Text('只比较本次会话最近索引目录内的现有源码，不含删除、权限与单独的暂存变化。'),
          for (final file in indexed.modified.take(30))
            SelectableText('修改 · ${file.path}'),
          for (final file in indexed.added.take(30))
            SelectableText('新增 · ${file.path}'),
          if (indexed.modified.length > 30 || indexed.added.length > 30)
            const Text('每类仅列前 30 个文件。'),
        ],
        if (view != null) ...[
          Text(
            'HEAD ${view.head.substring(0, 12)} · 核对 ${view.files.length} 个文件 · 差异 ${parts.length}',
            key: const ValueKey('git-summary'),
          ),
          const Text(
            '已暂存和未暂存合并显示。含 HEAD 中没有的文件（包括忽略项），不含已删除文件与权限变化。快照约一分钟后隐藏。',
          ),
          if (parts.isEmpty) const Text('当前范围内文件内容一致。'),
          for (final part in parts)
            if (path(part) case final file?)
              ExpansionTile(
                key: ValueKey('git-file-$file'),
                title: Text(file),
                subtitle: Text(
                  part.startsWith('diff --git a/new/') ? 'HEAD 中无此文件' : '已修改',
                ),
                expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SelectableText(
                    part,
                    style: const TextStyle(fontFamily: 'monospace'),
                  ),
                  if (linkedProject != null)
                    for (final at in projectLocations(
                      part,
                      file,
                      applied: true,
                      targets: const [],
                    ))
                      TextButton.icon(
                        key: ValueKey('git-source-$file-${at.line}'),
                        onPressed: () =>
                            inspectLocation(result, at, snapshot: view),
                        icon: const Icon(Icons.manage_search),
                        label: Text('核对当前源码与引用 · $file:${at.line}'),
                      ),
                ],
              ),
        ],
      ],
    );
  }

  Widget review(ProjectReportView r) {
    final assertions = linkedProject != null && r.failed > 0
        ? projectAssertions(r.diagnostics, r.paths)
        : const <AssertionLocation>[];
    final next = nextPath(r);
    final undo = r.phase == 'applied', writable = undo || r.phase == 'proposed';
    final files = r.coding?.created.map((c) => c.path).toSet() ?? <String>{};
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Divider(height: 28),
        Text(
          switch (r.phase) {
            'proposed' => '复测通过 · 等待逐文件核对',
            'applied' => '已写入并复测通过',
            'reverted' => '已回滚并复测原件',
            'unresolved' => '仍有失败，未写入源码',
            _ => '测试完成 · 未写入源码',
          },
          key: const ValueKey('desk-phase'),
          style: theme.textTheme.titleMedium,
        ),
        if (r.passed + r.failed == 0)
          if (r.language == 'dart')
            DartBuildReview(report: r)
          else
            const Text('原始项目编译失败，未执行测试。')
        else
          Text('原始测试通过 ${r.passed}，失败 ${r.failed}。'),
        if (r.recheckedPassed != null)
          Text(
            r.recheckedPassed == 0 && r.recheckedFailed == 0
                ? '原始编译错误已还原。'
                : '复测通过 ${r.recheckedPassed}，失败 ${r.recheckedFailed}。',
          ),
        if (r.caseResults case final cases?)
          ProjectCaseReview(cases: cases, attempts: r.attempts),
        if (assertions.isNotEmpty)
          ExpansionTile(
            key: const ValueKey('desk-assertions'),
            title: Text('定位原始失败断言 · ${assertions.length}'),
            expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text('只读打开授权目录内的当前测试源码。查看断言不会批准修改。'),
              for (final failure in assertions)
                ListTile(
                  key: ValueKey('desk-assert-${failure.path}-${failure.line}'),
                  title: Text(failure.name),
                  subtitle: Text(
                    '${failure.path}:${failure.line}:${failure.column}',
                  ),
                  trailing: const Icon(Icons.manage_search),
                  onTap: busy != null || confirming
                      ? null
                      : () => inspectAssertion(r, failure),
                ),
            ],
          ),
        if (r.coding?.steps.any(
              (s) =>
                  s.method == 'regroup' &&
                  (s.state == 'improved' || s.state == 'verified'),
            ) ==
            true)
          const Text(
            '本机按代数规则调整了运算顺序。浮点舍入可能变化，写入前请核对极值和精度要求。',
            key: ValueKey('desk-numeric-review'),
          ),
        if (r.coding != null) CodingReview(project: r),
        ExpansionTile(
          title: Text('原始诊断与检查范围 · ${r.paths.length} 个文件'),
          children: [
            SelectableText(
              '${visibleDiagnostics(r)}\n${r.paths.join("\n")}\n${r.fingerprint}',
            ),
          ],
        ),
        for (final part in sections(r))
          Builder(
            builder: (context) {
              final file = path(part);
              return ExpansionTile(
                key: ValueKey('desk-file-$file'),
                title: Text(
                  file ?? '未识别的差异',
                  key: file != null && file == next ? nextReview : null,
                ),
                subtitle: Text(
                  files.contains(file)
                      ? (undo ? '回滚会移除此文件' : '新文件')
                      : (undo ? '回滚会恢复原件' : '修改已有文件'),
                ),
                expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SelectableText(
                    part,
                    style: const TextStyle(fontFamily: 'monospace'),
                  ),
                  if (writable && file != null && linkedProject != null)
                    for (final at in projectLocations(
                      part,
                      file,
                      applied: undo,
                      targets:
                          r.coding?.steps
                              .where(
                                (s) =>
                                    s.path == file &&
                                    (s.state == 'improved' ||
                                        s.state == 'verified'),
                              )
                              .map((s) => s.symbol) ??
                          const <String>[],
                    ))
                      TextButton.icon(
                        key: ValueKey('desk-source-$file-${at.line}'),
                        onPressed: busy != null || confirming
                            ? null
                            : () => inspectLocation(r, at),
                        icon: const Icon(Icons.manage_search),
                        label: Text('核对当前源码与引用 · $file:${at.line}'),
                      ),
                  if (writable && file != null)
                    CheckboxListTile(
                      key: ValueKey('desk-accept-$file'),
                      title: Text(undo ? '已核对需要撤回的修改' : '已核对这份修改'),
                      value: reviewed.contains(file),
                      onChanged: confirming
                          ? null
                          : (v) => setState(() {
                              if (v == true) {
                                reviewed.add(file);
                              } else {
                                reviewed.remove(file);
                              }
                            }),
                    ),
                ],
              );
            },
          ),
        if (writable) ...[
          if (edit == null || files.isNotEmpty && create == null)
            Text(
              '请先在工作区授予文件编辑${files.isEmpty ? "" : "和创建"}权限。重新配对后可点击“核对上次修改”。',
            ),
          if (!confirming)
            KeyedSubtree(
              key: reviewButton,
              child: FilledButton(
                key: const ValueKey('desk-review'),
                onPressed: ready(r) ? confirm : null,
                child: Text(
                  '${undo ? "核对回滚" : "核对写入"} · ${reviewed.length}/${sections(r).length}',
                ),
              ),
            )
          else ...[
            Text(
              '${workspace.displayPath}\n${r.fingerprint}\n本次逐文件${undo ? "回滚" : "写入"}并复测。中断时可能只有部分文件生效。确认在 60 秒内有效。',
            ),
            Wrap(
              children: [
                TextButton(
                  onPressed: () {
                    expiry?.cancel();
                    setState(() => confirming = false);
                  },
                  child: const Text('取消'),
                ),
                FilledButton(
                  key: const ValueKey('desk-confirm'),
                  onPressed: ready(r)
                      ? () => run(undo ? 'rollback' : 'apply')
                      : null,
                  child: Text(undo ? '仅批准本次回滚' : '仅批准本次写入'),
                ),
              ],
            ),
          ],
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    if (away) return const SizedBox.shrink();
    final link = session;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              link == null
                  ? '连接本机编程工具'
                  : '${projectLanguage(link.language)} · 本机编程',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            TextButton(
              onPressed: widget.onExit,
              child: Text(
                link == null
                    ? (widget.takeDraft == null ? '返回' : '返回会话')
                    : '断开连接',
              ),
            ),
          ],
        ),
        if (link == null && busy == null) ...[
          if (defaultTargetPlatform == TargetPlatform.macOS)
            OutlinedButton.icon(
              key: const ValueKey('desk-launch'),
              onPressed: openProjectTools,
              icon: const Icon(Icons.open_in_new),
              label: const Text('选择并打开项目工具'),
            ),
          const Text('从 Orange-Project 复制配对码，或手动输入。两分钟内有效，仅限本机。'),
          const ExpansionTile(
            tilePadding: EdgeInsets.zero,
            title: Text('如何获取配对码？'),
            children: [
              ListTile(
                title: Text(
                  '打开 Orange-Project.command，输入 d 选择当前目录。只测试输入 t，启用编程模型输入 y。断线后可在原终端输入 r 获取新码，先核对原任务。',
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          if (opening?.checkpoint case final checkpoint?)
            Text('待核对 · ${taskLabel(checkpoint.id)}'),
          if (opening?.repairReview case final review?)
            Text('连接原项目助手，只读核对差异 · ${review.digest.substring(0, 12)}'),
          if (recoverable != null)
            OutlinedButton.icon(
              key: const ValueKey('desk-restore-input'),
              onPressed: restoreInput,
              icon: const Icon(Icons.restore),
              label: const Text('从原会话重新带入需求'),
            ),
          if (staged != null) ...[
            if (staged!.tests.isEmpty)
              Text(
                '已暂存单行需求 · ${staged!.text}\n切到后台会清除暂存。回到此页后可在两分钟内重新带入已保存的需求。',
              )
            else ...[
              Text('已暂存单行需求 · ${staged!.text}'),
              const Text('配对后在本机隔离运行以下测试，源码不会自动外发。'),
              for (final path in staged!.tests) Text(path),
            ],
            TextButton(
              onPressed: () => setState(() {
                staged = null;
                restored = null;
              }),
              child: const Text('丢弃暂存需求'),
            ),
          ],
          TextField(
            key: const ValueKey('desk-key'),
            controller: code,
            obscureText: true,
            enableSuggestions: false,
            autocorrect: false,
            onSubmitted: (_) => pair(),
            decoration: const InputDecoration(
              labelText: '一次性配对码',
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 10),
          ValueListenableBuilder<TextEditingValue>(
            valueListenable: code,
            builder: (context, value, _) {
              final paste = value.text.trim().isEmpty;
              final run = staged?.tests.isNotEmpty == true;
              return FilledButton.icon(
                key: const ValueKey('desk-pair'),
                onPressed: paste ? pastePairing : pair,
                icon: Icon(
                  paste ? Icons.content_paste_rounded : Icons.link_rounded,
                  size: 18,
                ),
                label: Text(
                  paste
                      ? (run ? '粘贴配对码并运行所列测试' : '粘贴配对码并连接')
                      : (run ? '连接并运行所列测试' : '连接当前项目'),
                ),
              );
            },
          ),
        ],
        if (busy != null) ...[
          if (!remoteOpen) const LinearProgressIndicator(),
          Text(busy!),
          if (diagnosing)
            TextButton(
              key: const ValueKey('diagnosis-pause'),
              onPressed: pauseDiagnosis
                  ? null
                  : () => setState(() => pauseDiagnosis = true),
              child: Text(pauseDiagnosis ? '完成当前步骤后暂停' : '暂停后续步骤'),
            ),
          if (repairTask case final task?)
            TextButton(
              key: const ValueKey('repair-pause'),
              onPressed: pauseRepair
                  ? null
                  : () => setState(() => pauseRepair = true),
              child: Text(
                '${taskLabel(task)} · ${pauseRepair ? "当前步骤结束后暂停" : "暂停后续查询"}',
              ),
            ),
          if (autoRoles)
            TextButton(
              key: const ValueKey('roles-pause-after'),
              onPressed: pauseAfterRole
                  ? null
                  : () => setState(() => pauseAfterRole = true),
              child: Text(pauseAfterRole ? '将于当前步骤结束后暂停' : '当前步骤结束后暂停'),
            ),
          TextButton(
            onPressed: () => setState(() {
              release(widget.handle);
              note = '已停止等待。写入中断时，先核对本机记录。';
            }),
            child: const Text('停止等待并断开'),
          ),
        ],
        if (note != null) Text(note!, key: const ValueKey('desk-notice')),
        if (agentTrace.isNotEmpty)
          ExpansionTile(
            key: const ValueKey('agent-trace'),
            title: const Text('查看修复过程'),
            children: [
              for (final (i, entry) in agentTrace.indexed)
                Align(
                  alignment: Alignment.centerLeft,
                  child: Text('${i + 1}. $entry'),
                ),
            ],
          ),
        if (syncFailures >= 3 &&
            plan?.schedule?.state == 'syncing' &&
            busy == null &&
            !confirming)
          OutlinedButton(
            key: const ValueKey('resume-sync'),
            onPressed: () {
              setState(() {
                syncFailures = 0;
                note = null;
              });
              watchPlan(advanceEpoch());
            },
            child: const Text('恢复查询原任务'),
          ),
        if (link != null && busy == null) ...[
          const Text('测试在隔离副本中执行。离开页面或切到后台会断开连接。修改源码需要单独批准。'),
          if (!confirming) gitPanel(),
          if (!confirming && plan != null)
            _ProjectGoalPlan(
              plan: plan!,
              onRemote: link.language == "rust" ? remote : null,
              coder: link.coder,
              hasReport: result != null,
              control: control,
              schedule: schedule,
              step: run,
              deleting: deleting,
              toggleDelete: () => setState(() {
                deleting = !deleting;
                reviewed.clear();
              }),
            ),
          if (!confirming && plan == null) ...[
            if (diagnosis case final progress?) diagnosisPanel(progress),
            if (note == null) guidance(link),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                OutlinedButton.icon(
                  key: const ValueKey('desk-check'),
                  onPressed: () => run('check'),
                  icon: const Icon(Icons.science_outlined),
                  label: const Text('运行测试'),
                ),
                if (result?.phase == 'checked' &&
                    result!.failed > 0 &&
                    _sourceRepair(result))
                  FilledButton.tonalIcon(
                    key: const ValueKey('desk-repair'),
                    onPressed: () => run('repair'),
                    icon: const Icon(Icons.build_outlined),
                    label: const Text('隔离修复并复测'),
                  ),
                OutlinedButton(
                  key: const ValueKey('desk-restore'),
                  onPressed: () => run('review'),
                  child: const Text('核对上次修改'),
                ),
              ],
            ),
            if (link.language == 'python' || link.language == 'typescript')
              Text(
                link.language == 'python'
                    ? 'Python 3.12 · 先检查语法，再用 unittest 运行 tests/test_*.py'
                    : 'TypeScript 6.0.3 · 离线严格类型检查后用 Node 22 运行 tests/*.test.ts',
              ),
            if ((link.language == 'dart' || link.language == 'rust') &&
                result?.phase != 'applied' &&
                result?.phase != 'proposed')
              ExpansionTile(
                key: const ValueKey('scope-tests'),
                title: const Text('大型仓库 · 限定 Flutter 测试'),
                expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text(
                    '从仓库根目录填写测试入口，每行一个。仅加载本包相关导入、清单与测试，在禁网副本运行。需要匹配的本机 Flutter SDK 和离线依赖。',
                  ),
                  if (linkedProject != null)
                    TextButton.icon(
                      key: const ValueKey('scope-suggest'),
                      onPressed: suggestingTests ? null : suggestTests,
                      icon: const Icon(Icons.manage_search),
                      label: Text(
                        suggestingTests ? '正在检查测试依赖' : '根据最近的 Dart 查找推荐测试',
                      ),
                    ),
                  if (suggestionNote != null) Text(suggestionNote!),
                  TextField(
                    key: const ValueKey('scope-paths'),
                    onChanged: (_) {
                      if (suggestionNote != null) {
                        setState(() => suggestionNote = null);
                      }
                    },
                    controller: scopeTests,
                    minLines: 1,
                    maxLines: 8,
                    decoration: const InputDecoration(
                      labelText: '测试路径',
                      hintText: 'apps/desktop/test/project_location_test.dart',
                    ),
                  ),
                  OutlinedButton(
                    key: const ValueKey('scope-check'),
                    onPressed: () => run('check_set'),
                    child: const Text('运行选定测试'),
                  ),
                ],
              ),
            if (_sourceRepair(result) && linkedProject != null)
              ExpansionTile(
                key: const ValueKey('desk-source-device'),
                initiallyExpanded: requestsCodexRepair(deviceGoal.text),
                title: Text(
                  requestsCodexRepair(deviceGoal.text)
                      ? 'Codex 与自有设备修复'
                      : '让自有设备分析并修复',
                ),
                subtitle: const Text('预览选中的表达式或返回类型，批准后用 9B 生成建议并在本机复测。'),
                expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _RepairPanel(
                    key: ValueKey('source-repair-${result!.fingerprint}'),
                    handle: widget.handle,
                    goal: deviceGoal,
                    request: (objective) => ProjectRepairRequest(
                      project: linkedProject!,
                      scope: scope,
                      session: link.id,
                      reviewed: result!.fingerprint,
                      objective: objective,
                    ),
                    resolve: resolveRepair,
                    package: true,
                  ),
                ],
              ),
            if (_sourceRepair(result))
              _ScopeEditor(
                key: ValueKey(result!.fingerprint),
                report: result!,
                session: link.id,
                project: linkedProject,
                handle: widget.handle,
                scope: scope,
                onPreview: (payload) => run('patch_sources', patch: payload),
                onAgent: null,
                checkedDeviceBatch: null,
                retry: sourceRetry,
              ),
            if (_scoped(result) &&
                result!.failed > 0 &&
                const {'checked', 'unresolved'}.contains(result!.phase)) ...[
              if (linkedProject != null)
                _RepairPanel(
                  key: ValueKey('repair-${result!.fingerprint}'),
                  handle: widget.handle,
                  goal: goal,
                  request: (objective) => ProjectRepairRequest(
                    project: linkedProject!,
                    scope: scope,
                    session: link.id,
                    reviewed: result!.fingerprint,
                    objective: objective,
                  ),
                  resolve: resolveRepair,
                ),
              _ScopeEditor(
                key: ValueKey(result!.fingerprint),
                report: result!,
                session: link.id,
                project: linkedProject,
                handle: widget.handle,
                scope: scope,
                onPreview: (payload) => run('patch_set', patch: payload),
                onAgent: plan == null ? runAgent : null,
                checkedDeviceBatch: checkedDeviceBatch,
              ),
            ],
            if (link.coder &&
                result?.phase != 'applied' &&
                !_scoped(result)) ...[
              const SizedBox(height: 14),
              TextField(
                key: const ValueKey('desk-goal'),
                controller: goal,
                decoration: const InputDecoration(
                  labelText: '编程需求',
                  hintText: '说明希望通过哪些测试',
                  border: OutlineInputBorder(),
                ),
              ),
              ExpansionTile(
                title: const Text('可选 · 声明新文件和函数接口'),
                children: [
                  TextField(
                    key: const ValueKey('desk-declarations'),
                    controller: declarations,
                    minLines: 2,
                    maxLines: 8,
                    decoration: InputDecoration(
                      hintText: link.language == 'dart'
                          ? 'lib/labels.dart | String normalize(String s);'
                          : 'src/labels.rs | pub fn normalize(s: &str) -> String;',
                      helperText: '每行一个接口，最多 8 行。清空后由工具判断是否需要新文件。',
                    ),
                  ),
                ],
              ),
              if (result?.phase == 'checked' &&
                  (result!.failed > 0 || result!.passed == 0))
                ExpansionTile(
                  key: const ValueKey('plan-options'),
                  title: const Text('保存为长期项目目标'),
                  children: [
                    const Text(
                      '保存本次测试的文件摘要、需求与调用预算。配对后可继续，批准写入后自动独立复测。不会自动写入。',
                    ),
                    DropdownButtonFormField<int>(
                      key: const ValueKey('plan-limit'),
                      initialValue: budget,
                      decoration: const InputDecoration(
                        labelText: '整个目标的模型调用上限',
                      ),
                      items: [
                        for (final n in [1, 3, 6, 12])
                          DropdownMenuItem(value: n, child: Text('$n 次')),
                      ],
                      onChanged: (n) => setState(() => budget = n ?? 6),
                    ),
                    OutlinedButton(
                      key: const ValueKey('plan-create'),
                      onPressed: () => control('create'),
                      child: const Text('保存目标与测试起点'),
                    ),
                  ],
                ),
              FilledButton.icon(
                key: const ValueKey('desk-code'),
                onPressed: () =>
                    run(declarations.text.trim().isEmpty ? 'code' : 'create'),
                icon: const Icon(Icons.auto_fix_high_outlined),
                label: const Text('用本机 0.5B 生成并复测'),
              ),
            ] else if (!link.coder &&
                !_scoped(result) &&
                !_sourceRepair(result))
              const Text('无需编程模型即可运行测试、修复失败用例或核对已有修改。'),
          ],
          if (!deleting && result != null) review(result!),
        ],
      ],
    );
  }
}
