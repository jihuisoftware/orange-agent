import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/services.dart';

import 'chat_gateway.dart';
import 'chat_reference.dart';
import 'chat_routes.dart' show LocalServiceDialog;
import 'src/rust/api/memory.dart' show MemorySelection;
import 'src/rust/api/goals.dart'
    show GoalOrigin, GoalSummary, listStudioTextGoals;
import 'extensions_panel.dart';
import 'studio_tools.dart' show toolScope;
import 'studio_deliveries.dart';
import 'tool_flow_plan.dart';
import 'studio_sources.dart';
import 'owned_model.dart';
import 'owned_path.dart';
import 'src/rust/api/owned_node.dart';
import 'model_controller.dart';
import 'agent_controller.dart';
import 'studio_activity.dart';
import 'studio_goal_strip.dart';
import 'studio_service_strip.dart';
import 'studio_lookup.dart';
import 'text_goal_session.dart';
import 'mission_driver.dart';
import 'studio_mission.dart';
import 'src/rust/api/collaboration.dart' as coop;
import 'personal_navigation.dart';
import 'personal_identity.dart'
    show PersonalDraft, PersonalExcerpt, SharedTaskSource;
import 'project_progress.dart';
import 'run_phase.dart';
import 'src/rust/api/host.dart';
import 'src/rust/api/studio.dart';
import 'studio_controller.dart';
import 'studio_context.dart';
import 'studio_budget.dart';
import 'studio_attachment.dart';
import 'vision_dialog.dart';
import 'studio_markdown.dart';
import 'research/desk.dart';
import 'research/sales_desk.dart';
import 'research/sales_history.dart';
import 'studio_model_picker.dart';
import 'studio_routing.dart';
import 'studio_queue.dart';
import 'task_preview.dart';
import 'personal_task.dart' show DelegationLink;
import 'project_recall.dart';
import 'tool_capabilities.dart';
import 'session_lesson.dart';
import 'personal_inference.dart';

part 'studio_project_handoff.dart';

/// Persistent local chats are deliberately separate from device and tool sessions.
class StudioPanel extends StatefulWidget {
  const StudioPanel({
    super.key,
    required this.gateway,
    required this.workspaces,
    this.modelReady = true,
    this.localModel,
    this.memoryReference,
    this.memoryAccess,
    this.knowledgeReference,
    this.knowledgeAccess,
    this.modelInstance,
    this.coder = false,
    this.onTask,
    this.onProjectDesk,
    this.projectDesk,
    this.chooseFolder,
    this.onProjectDraft,
    this.onSharedTask,
    this.stageLesson,
    this.agent,
    this.goalSession,
    this.toWorkspaceDraft,
    this.missions,
  });
  final ChatGateway gateway;
  final AgentController? agent;
  final TextGoalSession? goalSession;
  final bool Function(String)? toWorkspaceDraft;
  final MissionDriver? missions;
  final List<WorkspaceView> workspaces;
  final bool modelReady;
  final ModelController? localModel;
  final ChatReference? Function()? memoryReference, knowledgeReference;
  final MemorySelection? Function()? memoryAccess;
  final KnowledgeScope? Function()? knowledgeAccess;
  final String? modelInstance;
  final bool coder;
  final bool Function(WorkspaceView)? onTask;
  final ValueChanged<WorkspaceView>? onProjectDesk;
  final Widget? projectDesk;
  final Future<({WorkspaceView? folder, String? error})> Function()?
  chooseFolder;
  final ValueChanged<ProjectDraft>? onProjectDraft;
  final ValueChanged<SharedTaskSource>? onSharedTask;
  final bool Function(String, String)? stageLesson;
  @override
  State<StudioPanel> createState() => StudioPanelState();
}

class StudioPanelState extends State<StudioPanel> {
  // This choice lives only in the foreground editor, never in a saved draft.
  TaskIntent? _selectedIntent;
  late final c = StudioController(widget.gateway);
  late final queue = StudioQueue(c.handle);
  Map<String, String> _lastPhases = {};
  StudioJob? get activeJob => queue.jobs
      .where(
        (job) =>
            job.project == c.projectId &&
            job.session == c.room?.head.id &&
            workingPhases.contains(job.phase),
      )
      .firstOrNull;

  void _queueChanged() {
    if (!mounted || c.hidden) return;
    final ended = queue.jobs
        .where(
          (j) =>
              workingPhases.contains(_lastPhases[j.id]) &&
              !workingPhases.contains(j.phase),
        )
        .toList();
    _lastPhases = {for (final j in queue.jobs) j.id: j.phase};
    setState(() {});
    if (ended.isEmpty) return;
    if (!c.busy &&
        !_dispatching &&
        !dirty &&
        ended.any((j) => j.session == displayed)) {
      unawaited(c.open(displayed!));
    }
    if (ModalRoute.of(context)?.isCurrent == true) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          content: Text(
            ended.length == 1
                ? '后台任务 · ${jobPhase(ended.first)}'
                : '有 ${ended.length} 个后台任务已更新',
          ),
          action: SnackBarAction(
            label: '查看',
            onPressed: () {
              if (mounted) unawaited(openQueue());
            },
          ),
        ),
      );
    }
  }

  Future<void> recoverSession(SessionRecovery item) async {
    final project = c.project;
    bool current() =>
        mounted &&
        !c.hidden &&
        !_dispatching &&
        !c.busy &&
        project != null &&
        !project.locked &&
        c.project == project &&
        project.id == item.head.projectId &&
        !item.head.archived;
    if (!current()) return;
    switch (item.state) {
      case 'review':
        final generation = c.generation;
        await queue.refresh();
        if (!mounted || !current() || !c.live(generation)) return;
        final job = queue.jobs
            .where(
              (j) =>
                  j.id == item.jobId &&
                  j.session == item.head.id &&
                  j.project == item.head.projectId &&
                  j.device == item.device &&
                  needsQueueReview(j),
            )
            .firstOrNull;
        if (job == null) {
          ScaffoldMessenger.maybeOf(context)
              ?.showSnackBar(const SnackBar(content: Text('队列状态已变化，请重新核对。')));
          return;
        }
        await reviewPausedJob(context, queue, job);
      case 'queued' || 'running' || 'paused' || 'stopping':
        await openQueue();
      case 'device_pending' || 'unknown' || 'draft':
        if (!await leave() || !current()) return;
        cleanEditor();
        clearSearch();
        setState(() {
          showList = false;
          activity = false;
          choosing = false;
        });
        await c.open(item.head.id, expected: item.head);
    }
  }

  int deliveryRevision = 0;
  bool openingDelivery = false;

  Future<void> openDelivery(StudioDelivery item) async {
    final project = c.project, head = c.room?.head, folder = linkedFolder;
    final generation = c.generation, handle = c.handle;
    if (openingDelivery ||
        project == null ||
        head == null ||
        head.archived ||
        head.unconfirmed ||
        project.locked ||
        project.id != head.projectId ||
        (project.workspaceId != null && folder == null)) {
      return;
    }
    final scope = toolScope(project, head);
    bool current() =>
        mounted &&
        c.live(generation) &&
        c.handle == handle &&
        !c.busy &&
        !dirty &&
        !_dispatching &&
        c.project == project &&
        c.room?.head == head &&
        linkedFolder == folder;
    if (!current()) return;
    openingDelivery = true;
    try {
      final rows = await studioDeliveries(handle: handle, scope: scope);
      if (!mounted || !current()) return;
      if (!rows.contains(item)) throw StateError('delivery changed');
      if (item.kind == 'repair') {
        if (folder == null ||
            widget.onProjectDraft == null ||
            !const {'proposed', 'applied', 'unknown'}.contains(item.state)) {
          throw StateError('project unavailable');
        }
        widget.onProjectDraft!((
          handle: handle,
          project: project.id,
          revision: project.revision,
          workspace: folder,
          origin: null,
          tests: const [],
          text: '',
          checkpoint: null,
          repairReview: (scope: scope, digest: item.digest),
        ));
        return;
      }
      if (!const {'markdown', 'sales'}.contains(item.kind)) return;
      await showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => item.kind == 'markdown'
            ? ResearchReadback(
                handle: handle,
                scope: scope,
                row: item,
                current: current,
              )
            : SalesDesk(
                handle: handle,
                project: project,
                head: head,
                current: current,
                reportOnly: item.id,
              ),
      );
    } catch (_) {
      if (mounted && current()) {
        ScaffoldMessenger.maybeOf(context)
            ?.showSnackBar(const SnackBar(content: Text('记录或项目授权已变化，请重新核对。')));
      }
    } finally {
      openingDelivery = false;
      if (mounted) {
        setState(() {
          deliveryRevision++;
          if (item.kind == 'sales') salesRevision++;
        });
      }
    }
  }

  Future<void> recoverTool(ToolRecovery item) async {
    final project = c.project;
    if (project == null ||
        project.locked ||
        _dispatching ||
        c.hidden ||
        c.busy) {
      return;
    }
    final session = item.head;
    final markdown =
        item.kind == 'markdown' &&
        session != null &&
        item.state == 'unknown' &&
        defaultTargetPlatform == TargetPlatform.macOS;
    final service =
        item.kind == 'service' &&
        session != null &&
        defaultTargetPlatform == TargetPlatform.macOS;
    final canCheck =
        item.kind == 'sales' &&
        item.state == 'unknown' &&
        defaultTargetPlatform == TargetPlatform.macOS;
    if (!service &&
        !markdown &&
        !canCheck &&
        !(item.kind == 'flow' &&
            const {'ready', 'skill', 'tool_error'}.contains(item.state))) {
      return;
    }
    if (session != null &&
        (session.projectId != project.id ||
            session.archived ||
            session.unconfirmed)) {
      return;
    }
    if (session != null && c.room?.head != session) {
      await recoverSession(
        SessionRecovery(head: session, state: 'draft', device: false),
      );
    }
    if (!mounted ||
        c.hidden ||
        c.busy ||
        c.project != project ||
        (session != null && (c.room?.head != session || dirty))) {
      return;
    }
    final generation = c.generation,
        handle = c.handle,
        workspace = linkedFolder;
    bool current() =>
        mounted &&
        c.live(generation) &&
        c.handle == handle &&
        !c.hidden &&
        !c.busy &&
        c.project == project &&
        (session == null || c.room?.head == session && !dirty) &&
        workspace == linkedFolder &&
        (project.workspaceId == null || workspace != null);
    if (!current()) return;
    try {
      final rows = await studioTaskRecovery(
        handle: handle,
        projectId: project.id,
        revision: project.revision,
      );
      if (!mounted || !current() || !rows.tools.contains(item)) return;
      if (markdown) {
        final saved = await studioDeliveries(
          handle: handle,
          scope: toolScope(project, session),
        );
        if (!current()) return;
        final receipt = saved
            .where(
              (d) =>
                  d.kind == 'markdown' &&
                  d.id == item.id &&
                  d.state == item.state,
            )
            .firstOrNull;
        if (receipt != null) await openDelivery(receipt);
        return;
      }
      if (service) {
        final links = await studioServiceJobs(
          handle: handle,
          projectId: project.id,
          projectRevision: project.revision,
          sessionId: session.id,
        );
        if (!mounted || !current()) return;
        final link = links
            .where(
              (row) =>
                  row.tag == item.id &&
                  row.sessionId == session.id &&
                  row.phase == item.state,
            )
            .firstOrNull;
        if (link == null) {
          ScaffoldMessenger.maybeOf(
            context,
          )?.showSnackBar(const SnackBar(content: Text('后台记录已变化，请刷新后重新核对。')));
          return;
        }
        await openServiceTask(link);
        return;
      }
      await showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => canCheck
            ? SalesDesk(
                handle: handle,
                project: project,
                head: session,
                current: current,
                reportOnly: item.id,
              )
            : ToolFlowDialog(
                gateway: widget.gateway,
                scope: toolScope(project, session),
                current: current,
                focus: item.id,
              ),
      );
      if (mounted) {
        setState(() {
          if (canCheck) {
            salesRevision++;
            deliveryRevision++;
          }
          serviceRevision++;
        });
      }
    } catch (_) {
      if (mounted && current()) {
        ScaffoldMessenger.maybeOf(context)
            ?.showSnackBar(const SnackBar(content: Text('记录或项目权限已变化，请重新核对。')));
      }
    }
  }

  /// Return to the live parent, never restore an old copy of its input.
  Future<bool> revealOrigin(GoalOrigin origin) async {
    final handle = c.handle;
    bool available() =>
        mounted &&
        !c.hidden &&
        !c.busy &&
        !dirty &&
        !_dispatching &&
        !_pickingFolder &&
        c.handle == handle &&
        PersonalNavigation.current(context) == PersonalSection.goal;
    if (!available()) return false;
    final ticket = c.generation;
    try {
      final stored = await openStudioSession(
        handle: handle,
        id: origin.sessionId,
      );
      if (!available() ||
          !c.live(ticket) ||
          stored.head.projectId != origin.projectId ||
          stored.head.archived) {
        return false;
      }
      if (c.projectId != origin.projectId) {
        await c.choose(origin.projectId);
      }
      if (!available() ||
          c.projectId != origin.projectId ||
          c.project?.locked != false) {
        return false;
      }
      if (c.room?.head != stored.head) {
        await c.open(origin.sessionId, expected: stored.head);
      }
      if (!available() || c.room?.head != stored.head) return false;
      clearSearch();
      setState(() {
        showList = false;
        activity = false;
      });
      return true;
    } catch (_) {
      return false;
    }
  }

  int serviceRevision = 0;
  int salesRevision = 0;

  StudioServiceSource? serviceSource(bool history) {
    final project = c.project, head = c.room?.head;
    if (!mounted ||
        c.hidden ||
        c.busy ||
        dirty ||
        project == null ||
        head == null ||
        project.locked ||
        head.archived ||
        head.unconfirmed ||
        activeJob != null) {
      return null;
    }
    final ordinals = history ? (choices.manual?.toList() ?? <int>[]) : <int>[];
    if (history && ordinals.isEmpty) return null;
    ordinals.sort();
    return StudioServiceSource(
      origin: GoalOrigin(
        projectId: project.id,
        projectRevision: project.revision,
        sessionId: head.id,
        sessionRevision: head.revision,
      ),
      ordinals: Uint32List.fromList(ordinals),
    );
  }

  Future<void> openServiceTask(StudioServiceLink link) async {
    if (!mounted || c.hidden || c.busy || _dispatching || _pickingFolder) {
      return;
    }
    if (dirty && !await _saveEditor()) return;
    final project = c.project, handle = c.handle;
    bool current() =>
        mounted &&
        !c.hidden &&
        !c.busy &&
        c.handle == handle &&
        project != null &&
        !project.locked &&
        c.project == project &&
        c.room?.head.id == link.sessionId &&
        c.room?.head.archived == false;
    if (!mounted || !current()) return;
    final issue = await openIndependentService(
      context,
      current: current,
      studioHost: handle,
      focus: link,
      toWorkspaceDraft: widget.toWorkspaceDraft,
    );
    if (mounted) {
      setState(() => serviceRevision++);
      if (issue != null && current()) {
        ScaffoldMessenger.maybeOf(context)
            ?.showSnackBar(SnackBar(content: Text(issue)));
      }
    }
  }

  Future<void> openQueue() async {
    if (!mounted || c.hidden || c.busy || _dispatching) return;
    if (dirty &&
        (!draft.value.composing.isValid || draft.value.composing.isCollapsed)) {
      await _saveEditor();
      if (!mounted || c.hidden || c.busy || _dispatching) return;
    }
    unawaited(queue.refresh());
    final target = await showDialog<StudioJob>(
      context: context,
      builder: (_) => StudioQueueDialog(
        queue: queue,
        project: c.projectId,
        workbench: workbenchInput,
        source: serviceSource,
      ),
    );
    if (mounted) setState(() => serviceRevision++);
    if (target == null ||
        !mounted ||
        c.hidden ||
        c.busy ||
        !await leave() ||
        !mounted ||
        c.hidden) {
      return;
    }
    cleanEditor();
    clearSearch();
    if (target.project != c.projectId) await c.choose(target.project);
    if (!mounted ||
        c.hidden ||
        c.project?.locked != false ||
        c.projectId != target.project) {
      return;
    }
    setState(() {
      showList = false;
      activity = false;
    });
    await c.open(target.session);
  }

  Future<void> enqueue() async {
    if (_dispatching ||
        !canSend ||
        c.busy ||
        c.hidden ||
        c.project?.locked != false ||
        activeJob != null ||
        draft.text.trim().isEmpty) {
      return;
    }
    final text = draft.text;
    if (blockPrivateTransfer(text)) return;
    final target = remote;
    final local = target == null ? connection?.modelId : null;
    final prefs = _preferences;
    final plan = choices.plan(turns, text);
    if (!plan.valid) {
      setState(() => choosing = true);
      return;
    }
    setState(() => _dispatching = true);
    try {
      if (!await _saveEditor() ||
          !mounted ||
          c.hidden ||
          c.busy ||
          c.room == null ||
          draft.text != text ||
          _preferences != prefs) {
        return;
      }
      final room = c.room!;
      final generation = c.generation;
      final input = SessionInput(room, text, plan.selection);
      String? networkReview;
      var route = pickerLabel;
      if (target != null) {
        final link = await readOwnedLink(handle: c.handle, peer: target.peer);
        if (!mounted ||
            !c.live(generation) ||
            c.busy ||
            c.room?.head != room.head ||
            draft.text != text ||
            _preferences != prefs) {
          return;
        }
        final path = OwnedPath.fromLink(target.peer, link);
        if (path == null) {
          ScaffoldMessenger.maybeOf(context)
              ?.showSnackBar(const SnackBar(content: Text('设备网络授权待核对，未加入队列。')));
          return;
        }
        networkReview = path.review;
        route = '$deviceName · 配对地址 ${target.endpoint}\n${path.label}';
      }
      if (!mounted || !c.live(generation)) return;
      final order = await showDialog<JobOrder>(
        context: context,
        builder: (_) => ReviewQueuedTurn(
          route: route,
          input: input.payload,
          limit: input.selection.outputLimit,
          parents: queue.jobs
              .where(
                (j) =>
                    j.project == c.projectId &&
                    j.session != room.head.id &&
                    const {'queued', 'running', 'paused'}.contains(j.phase),
              )
              .toList(),
        ),
      );
      if (order == null ||
          !mounted ||
          !c.live(generation) ||
          c.busy ||
          !canSend ||
          draft.text != text ||
          c.room?.head != room.head ||
          _preferences != prefs ||
          target == null && connection?.modelId != local) {
        return;
      }
      await input.enqueue(
        c.handle,
        localId: local,
        device: target,
        networkReview: networkReview,
        priority: order.priority,
        codex: order.codex,
        after: order.after,
      );
      if (!mounted || c.hidden) return;
      if (c.live(generation) &&
          !c.busy &&
          c.room?.head == room.head &&
          draft.text == text) {
        cleanEditor();
        clearSearch();
        await c.choose(room.head.projectId);
      }
      if (mounted && !c.hidden) {
        unawaited(queue.refresh());
        editor.requestFocus();
      }
    } catch (e) {
      if (mounted && !c.hidden) {
        unawaited(queue.refresh());
        ScaffoldMessenger.maybeOf(context)
            ?.showSnackBar(SnackBar(content: Text(c.describe(e))));
      }
    } finally {
      if (mounted) setState(() => _dispatching = false);
    }
  }

  final search = TextEditingController(), draft = TextEditingController();
  final editor = FocusNode(), finder = FocusNode();
  final scroll = ScrollController();
  Timer? debounce;
  bool showList = false, activity = false;
  bool visitedBackups = false;
  bool _pickingFolder = false;
  bool choosing = false;
  ModelConnectionView? connection;
  String? editingModel;
  int identityTicket = 0;
  bool inspecting = false;
  String? get sourceModel => c.room?.modelId ?? editingModel;
  bool get differentModel =>
      remote == null &&
      connection != null &&
      !(sourceModel?.startsWith("owned:") ?? false) &&
      sourceModel != null &&
      sourceModel != connection!.modelId;
  bool get canSend =>
      !_composing &&
      !_unavailable &&
      !_wrongProfile &&
      draft.text.trim() != ModelNeed.localMarker.trim() &&
      (remote != null
          ? _path != null && !modelNeed(draft.text).localOnly
          : connection != null && !differentModel);
  String get modelLabel => widget.coder ? '代码 0.5B' : '通用 0.5B';

  OwnedDevice? remote;
  OwnedPath? _path;
  int _pathGeneration = 0;
  bool _readingPath = false;

  // Saved model preferences do not authorize a transport. Read only the
  // local registration when restoring a session or choosing a paired device.
  void _setDestination(OwnedDevice? device, [OwnedPath? selection]) {
    final generation = ++_pathGeneration;
    remote = device;
    _path = selection;
    _readingPath =
        device != null && device.state == 'ready' && selection == null;
    if (_readingPath) unawaited(_restorePath(device!, generation));
  }

  Future<void> _restorePath(OwnedDevice device, int generation) async {
    OwnedPath? path;
    try {
      final link = await readOwnedLink(handle: c.handle, peer: device.peer);
      path = OwnedPath.fromLink(device.peer, link);
    } on Object {
      // An unreadable registration is never permission to use the LAN.
    }
    if (!mounted ||
        c.hidden ||
        generation != _pathGeneration ||
        remote != device) {
      return;
    }
    setState(() {
      _path = path;
      _readingPath = false;
    });
  }

  String? _initializedBlankProject;
  Timer? _saveTimer;
  int _observedWrites = 0;
  bool _dispatching = false;
  String _preferredLocal = 'current';
  String get _localProfile =>
      widget.localModel == null || widget.localModel?.view == null
      ? 'current'
      : widget.coder
      ? 'coder'
      : 'general';
  bool get _wrongProfile =>
      remote == null &&
      _preferredLocal != 'current' &&
      _localProfile != 'current' &&
      _localProfile != _preferredLocal;
  bool get _unavailable => remote != null && remote!.state != 'ready';
  StudioPreferences get _preferences => StudioPreferences(
    device: remote,
    localProfile: remote == null
        ? (_preferredLocal == 'current' && !differentModel
              ? _localProfile
              : _preferredLocal)
        : 'current',
    protocol: choices.protocol,
    outputLimit: choices.outputLimit,
    recentDevice: remote != null && choices.recentDevice,
  );

  void _toggleActivity() {
    final opening = !activity;
    setState(() => activity = opening);
    // Saving a new session changes the project revision. Start that write
    // before presenting a hand-off tied to the previous revision.
    if (opening &&
        dirty &&
        !c.busy &&
        !c.hidden &&
        !_dispatching &&
        (!draft.value.composing.isValid || draft.value.composing.isCollapsed)) {
      unawaited(_saveEditor());
    }
  }

  void _scheduleSave() {
    _saveTimer?.cancel();
    if (c.hidden || c.sending || _dispatching) return;
    _saveTimer = Timer(const Duration(milliseconds: 650), () {
      if (!mounted || c.hidden || c.sending || _dispatching) return;
      if (c.busy ||
          ModalRoute.of(context)?.isCurrent == false ||
          draft.value.composing.isValid && !draft.value.composing.isCollapsed) {
        _scheduleSave();
        return;
      }
      unawaited(_saveEditor());
    });
  }

  Future<bool> _saveEditor() async {
    if (_composing) return false;
    _saveTimer?.cancel();
    if (c.busy ||
        c.hidden ||
        c.project?.locked != false ||
        c.room?.head.unconfirmed == true ||
        c.room?.head.archived == true) {
      return false;
    }
    final prefs = _preferences;
    if (!dirty &&
        (c.room == null ||
            !choices.preferencesChanged(
              c.room?.preferences,
              prefs,
              selectedLocal: _preferredLocal,
            ))) {
      return true;
    }
    if (_wrongProfile || differentModel && c.room?.modelId == null) {
      return false;
    }
    return c.checkpoint(draft.text, prefs);
  }

  void _restoreDefaults(StudioPreferences? saved) {
    _setDestination(saved?.device);
    _preferredLocal = saved?.localProfile ?? 'current';
    choices = TurnChoices(localContextTokens: connection?.contextTokens);
    choosing = false;
    if (saved != null) {
      choices.outputLimit = saved.outputLimit;
      choices.protocol = saved.protocol;
    }
    final d = remote;
    if (d != null) {
      choices.recentSource = 'owned:${d.peer}:${d.modelSha256}';
      choices.useRecentDevice(saved?.recentDevice == true);
    }
  }

  void _updateChoices() {
    setState(() {});
    _scheduleSave();
  }

  String get deviceName {
    final d = remote;
    if (d == null) return '';
    if (_unavailable) return '原设备不可用';
    return '${d.backend == 'nvidia-llama.cpp' ? 'GPU' : 'CPU'} · ${ownedModelLabel(d.modelSha256)}';
  }

  String get pickerLabel => remote == null
      ? (connection == null ? '选择模型' : '本机 · $modelLabel')
      : deviceName;

  bool selectDevice(OwnedDevice? device, {OwnedPath? path}) {
    if (!mounted || c.busy || c.hidden || c.room?.head.unconfirmed == true) {
      return false;
    }
    setState(() {
      _setDestination(device, path);
      _preferredLocal = device == null ? _localProfile : 'current';
      resetChoices();
      _scheduleSave();
      showList = false;
      activity = false;
    });
    return true;
  }

  Future<void> projectTools({ToolFlowIntent? flow}) async {
    if (c.busy || c.hidden || c.project?.locked != false) return;
    if (dirty && !await _saveEditor()) return;
    if (!mounted || c.busy || c.hidden || c.project?.locked != false) return;
    _saveTimer?.cancel();
    final project = c.project!, handle = c.handle, generation = c.generation;
    final workspace = scopes
        .where((w) => w.workspaceId == project.workspaceId)
        .firstOrNull;
    final head = c.room?.head;
    final scope = toolScope(project, head);
    bool current() =>
        mounted &&
        !c.hidden &&
        !c.busy &&
        c.generation == generation &&
        c.handle == handle &&
        c.project == project &&
        c.room?.head == head &&
        (project.workspaceId == null ||
            (workspace != null && scopes.contains(workspace)));
    Future<bool> verify() async {
      if (!current()) return false;
      try {
        await validateStudioToolScope(handle: handle, scope: scope);
        return current();
      } catch (_) {
        return false;
      }
    }

    if (!await verify()) {
      if (mounted && current()) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          const SnackBar(content: Text('无法核对项目或会话，请先刷新并处理未确认的请求。')),
        );
      }
      return;
    }
    if (!mounted || !current()) return;
    final gateway = widget.gateway;
    if (flow != null) {
      await showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => ToolFlowDialog(
          gateway: gateway,
          scope: scope,
          current: current,
          seed: flow,
        ),
      );
      if (mounted) setState(() => serviceRevision++);
      return;
    }
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => Dialog(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 780, maxHeight: 760),
          child: Column(
            children: [
              ListTile(
                title: Text(
                  '项目工具 · ${project.title}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: Text(
                  head == null
                      ? '仅当前项目 · 每次调用须单独批准'
                      : '当前会话 · ${head.title} · 每次调用须单独批准',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: IconButton(
                  key: const ValueKey('studio-tools-close'),
                  onPressed: () => Navigator.pop(ctx),
                  icon: const Icon(Icons.close),
                  tooltip: '关闭项目工具',
                ),
              ),
              Expanded(
                child: SingleChildScrollView(
                  child: ExtensionsPanel(
                    gateway: gateway,
                    project: (
                      scope: scope,
                      current: current,
                      verify: verify,
                      cite: (ref) async {
                        if (current() && await verify() && current()) {
                          await openSources(tool: ref);
                        }
                      },
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (mounted) setState(() => serviceRevision++);
  }

  Future<void> openSources({ChatReference? tool}) async {
    if (c.busy || c.hidden || c.project?.locked != false) return;
    if (dirty && !await _saveEditor()) return;
    if (!mounted || c.busy || c.hidden || c.project?.locked != false) return;
    _saveTimer?.cancel();
    final project = c.project!;
    final workspace = scopes
        .where((w) => w.workspaceId == project.workspaceId)
        .firstOrNull;
    final identity =
        remote == null && !widget.coder && !differentModel && !_wrongProfile
        ? connection?.modelId
        : null;
    final id = await showDialog<String>(
      context: context,
      builder: (_) => StudioSources(
        gateway: widget.gateway,
        activeSession: c.room?.head.id,
        project: project,
        tool: tool,
        scope: workspace == null
            ? null
            : HostWorkspaceRef(
                workspaceId: workspace.workspaceId,
                permissionVersion: workspace.permissionVersion,
                sessionToken: workspace.sessionToken!,
              ),
        isCurrent: () =>
            mounted &&
            !c.hidden &&
            c.project == project &&
            (workspace == null || scopes.contains(workspace)) &&
            (identity == null || connection?.modelId == identity),
        localIdentity: identity,
        localContextTokens: identity == null ? null : connection?.contextTokens,
        protocol: choices.protocol,
        memory: widget.memoryReference,
        memoryAccess: widget.memoryAccess,
        knowledge: widget.knowledgeReference,
        knowledgeAccess: widget.knowledgeAccess,
      ),
    );
    if (tool != null ||
        !mounted ||
        c.hidden ||
        c.busy ||
        id == null ||
        c.project != project) {
      return;
    }
    setState(() {
      choosing = false;
      activity = false;
    });
    await open(id);
  }

  Future<void> reviewLesson(SessionLesson lesson) async {
    final room = c.room;
    final project = c.project;
    final generation = c.generation;
    if (room == null ||
        project == null ||
        project.workspaceId != null ||
        project.locked ||
        widget.stageLesson == null ||
        c.busy ||
        c.hidden) {
      return;
    }
    final accepted = await confirm(
      '提炼第 ${lesson.ordinal} 轮经验',
      '${lesson.question}\n\n${lesson.excerpt}\n\n这是本机模型回答的原文摘录，可能有误。将复制到独立的个人记忆草稿。保存后删除会话不会删除这份副本。',
      '带入草稿',
    );
    if (!accepted ||
        !mounted ||
        !c.live(generation) ||
        c.busy ||
        c.project != project ||
        c.room?.head != room.head) {
      return;
    }
    try {
      final fresh = await openStudioSession(handle: c.handle, id: room.head.id);
      if (!mounted ||
          !c.live(generation) ||
          c.busy ||
          c.project != project ||
          fresh.head != room.head) {
        return;
      }
      final latest = SessionLesson.from(fresh, lesson.ordinal - 1);
      if (latest == null ||
          latest.question != lesson.question ||
          latest.excerpt != lesson.excerpt) {
        throw StateError('source changed');
      }
      final source =
          '摘自会话 ${room.head.id.substring(0, 8)} · 第 ${lesson.ordinal} 轮';
      if (widget.stageLesson!(
        latest.question,
        '${latest.excerpt}\n\n$source',
      )) {
        return;
      }
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(content: Text('请先在个人记忆中授权写入，并保存或清空已有编辑。')),
      );
    } catch (_) {
      if (mounted && !c.hidden) {
        ScaffoldMessenger.maybeOf(context)
            ?.showSnackBar(const SnackBar(content: Text('原会话已变化，未复制内容。')));
      }
    }
  }

  PersonalDraft? shareableDraft() {
    final text = draft.text,
        owner = c.handle,
        room = c.room?.head.id,
        project = c.projectId;
    if (ModelNeed.requiresLocal(text)) return null;
    final folder = c.project?.workspaceId;
    final access = folder == null
        ? null
        : scopes.where((w) => w.workspaceId == folder).firstOrNull;
    bool current() =>
        mounted &&
        c.handle == owner &&
        !c.hidden &&
        !c.busy &&
        !_dispatching &&
        c.projectId == project &&
        c.room?.head.id == room &&
        c.project?.locked == false &&
        c.room?.head.unconfirmed != true &&
        activeJob == null &&
        c.room?.head.archived != true &&
        c.project?.workspaceId == folder &&
        (folder == null ||
            access != null &&
                scopes.any(
                  (w) =>
                      w.workspaceId == folder &&
                      w.permissionVersion == access.permissionVersion &&
                      w.sessionToken == access.sessionToken,
                )) &&
        draft.text == text;
    return text.trim().isNotEmpty && current()
        ? (text: text, current: current)
        : null;
  }

  // The independent service has its own profile. Never forward a workspace
  // reference, session token, file or an implicitly chosen history window.
  PersonalExcerpt? workbenchInput(bool includeSelection) {
    if (!mounted || queue.concealed) return null;
    final base = shareableDraft();
    final project = c.project;
    final head = c.room?.head;
    if (base == null || project == null) return null;
    final excerpt = includeSelection ? shareableExcerpt() : null;
    if (includeSelection && excerpt == null) return null;
    final generation = c.generation;
    bool current() =>
        base.current() &&
        !queue.concealed &&
        c.live(generation) &&
        c.project == project &&
        c.room?.head == head &&
        (excerpt?.current() ?? true);
    Future<bool> verify() async {
      if (!current()) return false;
      final projects = await studioProjects(handle: c.handle);
      if (!current() || !projects.contains(project)) return false;
      if (excerpt != null) return await excerpt.verify() && current();
      if (head == null) return current();
      final room = await openStudioSession(handle: c.handle, id: head.id);
      return current() && room.head == head && room.draft == base.text;
    }

    return (
      text: excerpt?.text ?? base.text,
      count: excerpt?.count ?? 0,
      current: current,
      verify: verify,
    );
  }

  PersonalExcerpt? shareableExcerpt() {
    final base = shareableDraft();
    final room = c.room;
    final selected = choices.manual;
    if (base == null || room == null || selected == null || selected.isEmpty) {
      return null;
    }
    final plan = choices.plan(room.turns, base.text);
    if (!plan.valid) return null;
    final input = SessionInput(room, base.text, plan.selection);
    final refs = input.selection.ordinals;
    // Remote replies use their original result grant, never a studio copy.
    if (ModelNeed.restrictedHistory(
      room.turns,
      refs,
      requireLocalOrigin: true,
    )) {
      return null;
    }
    bool current() =>
        base.current() &&
        c.room?.head == room.head &&
        choices.manual?.length == refs.length &&
        refs.every((i) => choices.manual?.contains(i) == true);
    Future<bool> verify() async {
      if (!current()) return false;
      final fresh = await openStudioSession(handle: c.handle, id: room.head.id);
      return current() &&
          fresh.head == room.head &&
          !ModelNeed.restrictedHistory(
            fresh.turns,
            refs,
            requireLocalOrigin: true,
          ) &&
          SessionInput(fresh, base.text, input.selection).payload ==
              input.payload;
    }

    return (
      text: input.payload,
      count: refs.length,
      current: current,
      verify: verify,
    );
  }

  ModelNeed modelNeed(String text) {
    try {
      final plan = choices.plan(turns, text);
      return ModelNeed.fromTurn(
        text,
        turns,
        plan.selection,
        plan.bytes,
        plan.bytes <= StudioBudget.wireLimit &&
            plan.selection.ordinals.length <= StudioBudget.maxTurns,
        selectedTask: switch (_selectedIntent) {
          null => null,
          TaskIntent.engineering => TextTask.coding,
          TaskIntent.research ||
          TaskIntent.collaboration ||
          TaskIntent.writing => TextTask.reasoning,
          _ => TextTask.simple,
        },
      );
    } on FormatException {
      return const ModelNeed(valid: false, localOnly: true);
    }
  }

  bool blockPrivateTransfer(String text) {
    if (remote == null || !modelNeed(text).localOnly) return false;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('内容包含仅本机标记或疑似凭据，尚未发送。请选本机模型或移除敏感内容及相关历史。')),
    );
    return true;
  }

  Future<void> chooseModel() async {
    if (c.busy ||
        c.hidden ||
        _dispatching ||
        c.room?.head.unconfirmed == true) {
      return;
    }
    final origin = c.room?.head, project = c.projectId, local = connection;
    final before = remote, handle = c.handle;
    final activeProject = c.project;
    final compatible = !differentModel && !_wrongProfile;
    final choice = await showDialog<Object>(
      context: context,
      builder: (_) => StudioModelPicker(
        need: modelNeed(draft.text),
        purpose: switch (_selectedIntent ?? TaskIntent.infer(draft.text)) {
          TaskIntent.research => RoutePurpose.reading,
          TaskIntent.engineering => RoutePurpose.project,
          TaskIntent.collaboration => RoutePurpose.collaboration,
          TaskIntent.sales => RoutePurpose.sales,
          TaskIntent.tools => RoutePurpose.tools,
          _ => RoutePurpose.chat,
        },
        selected: before,
        projectName: activeProject?.locked == false
            ? activeProject?.title
            : null,
        preferred: activeProject?.preferredDevice,
        sharedTasks: widget.onSharedTask != null,
        localName: modelLabel,
        localSettings: widget.localModel != null,
        localConnected: local != null,
        localCompatible: compatible,
        load: (includeOwned) => studioModelDirectoryV2(
          handle: handle,
          localModelId: compatible ? local?.modelId : null,
          includeOwned: includeOwned,
        ),
      ),
    );
    if (!mounted ||
        c.hidden ||
        c.busy ||
        choice == null ||
        c.handle != handle ||
        c.room?.head != origin ||
        c.projectId != project ||
        remote != before) {
      return;
    }
    if (choice is ProjectModelChoice) {
      if (activeProject == null ||
          activeProject.locked ||
          c.project != activeProject) {
        return;
      }
      final device = choice.device;
      await c.setPreferred(activeProject, device);
      if (!mounted ||
          c.hidden ||
          c.busy ||
          c.projectId != project ||
          c.project?.locked != false ||
          c.project?.preferredDevice != device ||
          c.notice != null ||
          c.room?.head != origin ||
          remote != before) {
        return;
      }
      if (device != null) selectDevice(device, path: choice.path);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            device == null
                ? '新会话恢复使用本机，当前会话不变。'
                : '此项目新会话将首选 ${ownedModelLabel(device.modelSha256)}，仅发送你提交的内容。',
          ),
        ),
      );
    } else if (choice is StudioModelOption) {
      if (choice.device == null &&
          (local == null ||
              connection != local ||
              choice.localModelId != local.modelId)) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('本机模型已变化，请重新选择。')));
        return;
      }
      selectDevice(choice.device, path: OwnedPath.fromOption(choice));
    } else if (choice == ModelSetup.service || choice == ModelSetup.https) {
      await showDialog<void>(
        context: context,
        builder: (_) => LocalServiceDialog(
          api: widget.gateway,
          https: choice == ModelSetup.https,
        ),
      );
    } else if (choice == ModelSetup.sharedTask ||
        choice == ModelSetup.publicTask) {
      // Keep the local/owned model and draft untouched. An order is a
      // separate intent that requires its own pairing, selection and consent.
      widget.onSharedTask?.call(
        choice == ModelSetup.publicTask
            ? SharedTaskSource.public
            : SharedTaskSource.friends,
      );
    } else if (choice == ModelSetup.local) {
      selectDevice(null);
    } else if (choice == ModelSetup.devices || choice == ModelSetup.settings) {
      PersonalNavigation.jumpTo(
        context,
        choice == ModelSetup.devices
            ? PersonalSection.devices
            : PersonalSection.models,
      );
    }
  }

  Future<void> inspectModel() async {
    final ticket = ++identityTicket;
    connection = null;
    choices.localContextTokens = null;
    inspecting = widget.modelReady;
    if (!inspecting) return;
    try {
      final actual = await widget.gateway.localModel();
      if (!mounted || ticket != identityTicket) return;
      if ((actual.displayName == 'orange-local-qwen-coder-v1') ==
          widget.coder) {
        connection = actual;
        choices.localContextTokens = actual.contextTokens;
      }
    } catch (_) {
      // Keep the draft available. Only a verified connection enables sending.
    } finally {
      if (mounted && ticket == identityTicket) {
        setState(() => inspecting = false);
      }
    }
  }

  TurnChoices choices = TurnChoices();
  void resetChoices() {
    choosing = false;
    choices = TurnChoices(localContextTokens: connection?.contextTokens);
    if (remote case final d?) {
      choices.recentSource = 'owned:${d.peer}:${d.modelSha256}';
      choices.useRecentDevice(false);
    }
  }

  List<StudioTurn> get turns => c.room?.turns ?? const <StudioTurn>[];
  String? displayed;
  int count = 0;
  ColorScheme get colors => Theme.of(context).colorScheme;
  bool get dirty => draft.text != (c.room?.draft ?? '');
  bool get _composing =>
      draft.value.composing.isValid && !draft.value.composing.isCollapsed;
  bool _wasComposing = false;

  void _compositionChanged() {
    // Accepting an IME candidate can change only the composing range. In
    // that case TextField.onChanged won't refresh the action buttons.
    if (_wasComposing == _composing) return;
    _wasComposing = _composing;
    if (!_composing && dirty) _scheduleSave();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !c.hidden) setState(() {});
    });
  }

  List<WorkspaceView> get scopes => widget.workspaces
      .where(
        (w) => w.sessionAccess && w.permissionActive && w.sessionToken != null,
      )
      .toList();

  @override
  void initState() {
    super.initState();

    HardwareKeyboard.instance.addHandler(shortcuts);
    draft.addListener(_compositionChanged);
    c.addListener(sync);
    queue.addListener(_queueChanged);
    unawaited(queue.refresh());
    unawaited(inspectModel());
    unawaited(c.refresh());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Returning to the workbench must never revive a deleted goal snapshot.
    final active = PersonalNavigation.current(context);
    if (active == PersonalSection.resources) {
      visitedBackups = true;
    }
    if (active == PersonalSection.studio && visitedBackups) {
      visitedBackups = false;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !c.busy && !c.hidden) {
          unawaited(c.refresh());
        }
      });
    }
    if (active != PersonalSection.studio) {
      activity = false;
    }
  }

  @override
  void didUpdateWidget(StudioPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.modelReady != oldWidget.modelReady ||
        widget.modelInstance != oldWidget.modelInstance ||
        widget.coder != oldWidget.coder) {
      if (remote == null) {
        choices.manual = null;
        choices.clearPins();
        choosing = false;
      }
      unawaited(inspectModel());
    }
    final id = c.project?.workspaceId;
    if (id != null &&
        oldWidget.workspaces.where((w) => w.workspaceId == id).firstOrNull !=
            widget.workspaces.where((w) => w.workspaceId == id).firstOrNull) {
      hide();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && c.hidden) unawaited(c.refresh());
      });
    } else if (!_pickingFolder &&
        !c.busy &&
        !c.hidden &&
        !identical(oldWidget.workspaces, widget.workspaces)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !c.hidden && !c.busy) unawaited(c.refresh());
      });
    }
  }

  void sync() {
    if (!mounted) return;
    if (!c.hidden && queue.concealed) queue.reveal();
    final room = c.room;
    if (c.hidden ||
        c.project?.locked != false ||
        room == null ||
        room.head.id != displayed ||
        room.head.archived ||
        room.head.unconfirmed ||
        room.head.projectId != c.projectId) {
      _selectedIntent = null;
    }
    if (c.sending &&
        (!scroll.hasClients || scroll.position.extentAfter < 100)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && scroll.hasClients && c.sending) {
          scroll.jumpTo(scroll.position.maxScrollExtent);
        }
      });
    }
    if (!c.busy && _observedWrites != c.editorWrites && room != null) {
      // A user may still be typing while the checkpoint is in flight.
      // Only update the saved baseline. Never replace the live editor here.
      _observedWrites = c.editorWrites;
      displayed = room.head.id;
      count = room.turns.length;
      if (dirty) _scheduleSave();
    } else if (!c.busy &&
        (displayed != room?.head.id ||
            count != (room?.turns.length ?? 0) ||
            room?.head.unconfirmed == true)) {
      _saveTimer?.cancel();
      final previous = choices;
      final previousDevice = remote;
      _restoreDefaults(room?.preferences);
      if (room != null &&
          room.head.id == displayed &&
          room.head.projectId == c.projectId &&
          c.project?.locked == false &&
          !room.head.archived &&
          !room.head.unconfirmed &&
          previousDevice == remote &&
          room.turns.length > count) {
        choices.inheritPins(previous, room.turns);
      }
      displayed = room?.head.id;
      count = room?.turns.length ?? 0;
      editingModel = null;
      _selectedIntent = null;
      draft.text = room?.draft ?? '';
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && scroll.hasClients) {
          scroll.jumpTo(scroll.position.maxScrollExtent);
        }
      });
    }
    if (room != null) {
      _initializedBlankProject = null;
    } else if (!c.busy &&
        !c.hidden &&
        c.project?.locked == false &&
        _initializedBlankProject != c.projectId) {
      _initializedBlankProject = c.projectId;
      if (draft.text.isEmpty &&
          remote == null &&
          _preferredLocal == 'current') {
        _setDestination(c.project?.preferredDevice);
        resetChoices();
      }
    }
    setState(() {});
  }

  void hide() {
    _selectedIntent = null;
    _initializedBlankProject = null;
    _saveTimer?.cancel();
    debounce?.cancel();
    queue.conceal();
    c.suspend();
    _observedWrites = c.editorWrites;
    editingModel = null;
    _restoreDefaults(null);
    activity = false;
    displayed = null;
    count = 0;
    draft.clear();
    search.clear();
    showList = false;
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(shortcuts);
    draft.removeListener(_compositionChanged);

    debounce?.cancel();
    _saveTimer?.cancel();
    queue.removeListener(_queueChanged);
    queue.dispose();
    c.removeListener(sync);
    c.dispose();
    search.dispose();
    draft.dispose();
    editor.dispose();
    finder.dispose();
    scroll.dispose();
    super.dispose();
  }

  Future<bool> confirm(String title, String body, String button) async {
    final generation = c.generation;
    final yes = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Text(body),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(button),
          ),
        ],
      ),
    );
    return yes == true && mounted && c.live(generation);
  }

  Future<bool> checkpointForQuit() async {
    if (!dirty) return true;
    if (c.hidden || c.sending || _dispatching || c.busy) return false;
    return await _saveEditor() && !dirty;
  }

  Future<bool> leave() async {
    if (_composing) return false;
    if (activeJob != null && !dirty) return true;
    if (c.room?.head.unconfirmed == true || c.room?.head.archived == true) {
      return true;
    }
    if (await _saveEditor() && !dirty) return true;
    if (!mounted || c.hidden || c.busy) return false;
    return !dirty || await confirm('舍弃未保存的草稿？', '保存未完成，切换后会丢失当前编辑内容。', '舍弃草稿');
  }

  void cleanEditor() {
    _selectedIntent = null;
    _initializedBlankProject = null;
    _saveTimer?.cancel();
    editingModel = null;
    _restoreDefaults(null);
    draft.clear();
    displayed = null;
    count = 0;
  }

  void clearSearch() {
    debounce?.cancel();
    search.clear();
    c.query = '';
  }

  Future<void> create() async {
    if (c.busy || !await leave() || !mounted || c.hidden) return;
    cleanEditor();
    clearSearch();
    showList = false;
    await c.newSession();
    if (mounted && !c.hidden) editor.requestFocus();
  }

  Future<void> open(String id) async {
    if (c.busy) return;
    if (id == displayed) {
      setState(() => showList = false);
      return;
    }
    if (!await leave() || !mounted || c.hidden) return;
    cleanEditor();
    showList = false;
    await c.open(id);
  }

  Future<void> locate(WorkspaceView folder) async {
    final project = c.projectId, text = draft.text, target = remote;
    if (target == null || !validProjectInput(text) || _dispatching || c.busy) {
      return;
    }
    final roots = await showDialog<StudioLookupScope>(
      context: context,
      builder: (_) => LookupRoots(project: project, folder: folder),
    );
    if (!mounted ||
        roots == null ||
        c.hidden ||
        c.projectId != project ||
        remote != target ||
        !scopes.contains(folder) ||
        draft.text != text) {
      return;
    }
    await compose(true, lookup: roots);
  }

  Future<void> compose(bool send, {StudioLookupScope? lookup}) async {
    if (activeJob != null) return;
    if (c.busy ||
        c.hidden ||
        c.project == null ||
        c.project!.locked ||
        (!send && differentModel && c.room?.modelId == null) ||
        (send && (!canSend || draft.text.trim().isEmpty))) {
      return;
    }
    final before = draft.text;
    if (!send) {
      await _saveEditor();
      return;
    }
    if (_dispatching) return;
    if (blockPrivateTransfer(before)) return;
    if (lookup == null && !choices.plan(turns, before).valid) {
      setState(() => choosing = true);
      return;
    }
    final target = remote;
    final selectedPath = _path;
    final localId = connection?.modelId;
    final options = choices;
    StudioLookupResult? lookupResult;
    bool authorized() =>
        mounted &&
        !c.hidden &&
        target != null &&
        remote == target &&
        lookup != null &&
        c.projectId == lookup.project &&
        c.project?.locked == false &&
        scopes.any(
          (w) =>
              w.workspaceId == lookup.workspace.workspaceId &&
              w.permissionVersion == lookup.workspace.permissionVersion &&
              w.sessionToken == lookup.workspace.sessionToken,
        );
    if (lookup != null && !authorized()) return;
    setState(() {
      choosing = false;
      _dispatching = true;
    });
    try {
      if (!await _saveEditor() ||
          !mounted ||
          c.hidden ||
          c.busy ||
          draft.text != before ||
          remote != target ||
          !identical(choices, options) ||
          !canSend) {
        return;
      }
      if (target != null) {
        if (selectedPath == null || selectedPath != _path) return;
        await c.sendToDevice(
          target,
          before,
          options,
          path: selectedPath,
          lookup: lookup,
          approveLookup: (review) async {
            if (!authorized() || draft.text != before) return false;
            final yes = await showDialog<bool>(
              context: context,
              builder: (_) => LookupApproval(review: review, roots: lookup!),
            );
            return yes == true && authorized() && draft.text == before;
          },
          onLookup: (value) => lookupResult = value,
        );
      } else {
        if (connection?.modelId != localId) return;
        await c.compose(
          before,
          send: true,
          choices: options,
          expectedModel: localId,
        );
      }
    } finally {
      if (mounted) setState(() => _dispatching = false);
    }
    if (!mounted || c.hidden) return;
    if (c.query.isEmpty) clearSearch();
    if (lookup != null && lookupResult != null && authorized()) {
      final head = c.room?.head;
      final project = c.project!;
      final input = projectInputFor(project.id, c.room, draft.text);
      final folder = scopes
          .where((w) => w.workspaceId == lookup.workspace.workspaceId)
          .firstOrNull;
      final allow =
          widget.onProjectDraft != null &&
          input?.origin != null &&
          input!.text == before.trim() &&
          validProjectInput(input.text);
      final tests = await showDialog<List<String>>(
        context: context,
        builder: (_) => LookupResults(
          offerTests: allow,
          response: lookupResult!,
          handle: c.handle,
          roots: lookup,
          authorized: () =>
              authorized() && head != null && c.room?.head == head,
        ),
      );
      if (allow &&
          folder != null &&
          tests != null &&
          tests.isNotEmpty &&
          authorized() &&
          head == c.room?.head &&
          !c.busy &&
          scopes.contains(folder) &&
          project.revision == c.project?.revision &&
          projectInputFor(project.id, c.room, draft.text) == input) {
        widget.onProjectDraft!((
          handle: c.handle,
          project: project.id,
          revision: project.revision,
          workspace: folder,
          text: input.text,
          origin: input.origin,
          checkpoint: null,
          repairReview: null,
          tests: tests,
        ));
        return;
      }
    }
    if (mounted && !c.hidden && c.room?.head.unconfirmed != true) {
      editor.requestFocus();
    }
  }

  Future<({String title, HostWorkspaceRef? scope})?> askTitle(
    String caption, {
    String initial = '',
    bool project = false,
  }) async {
    final n = c.generation;
    var value = initial;
    WorkspaceView? chosen;
    final choices = scopes;
    final result = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, update) => AlertDialog(
          title: Text(caption),
          content: SizedBox(
            width: 380,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  TextFormField(
                    key: const ValueKey('studio-name'),
                    initialValue: initial,
                    maxLength: 80,
                    autofocus: true,
                    onChanged: (text) => update(() => value = text),
                    onFieldSubmitted: (text) {
                      if (text.trim().isNotEmpty) Navigator.pop(ctx, true);
                    },
                    decoration: const InputDecoration(
                      labelText: '名称',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  if (project) ...[
                    const SizedBox(height: 10),
                    DropdownButtonFormField<String>(
                      isExpanded: true,
                      initialValue: '',
                      decoration: const InputDecoration(
                        labelText: '关联已授权的工作区（可选）',
                        border: OutlineInputBorder(),
                      ),
                      items: [
                        const DropdownMenuItem(value: '', child: Text('仅整理会话')),
                        for (final w in choices)
                          DropdownMenuItem(
                            value: w.workspaceId,
                            child: Text(
                              w.displayPath,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                      ],
                      onChanged: (id) => update(
                        () => chosen = choices
                            .where((w) => w.workspaceId == id)
                            .firstOrNull,
                      ),
                    ),
                    const SizedBox(height: 10),
                    Text(
                      chosen == null
                          ? '项目保存在这台设备上。需要关联目录时，请先在工作区授权。'
                          : '打开项目时会核对原目录权限。对话不会自动读取目录内容，撤销授权后项目会锁定。',
                    ),
                  ],
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              key: const ValueKey('studio-name-ok'),
              onPressed: value.trim().isEmpty
                  ? null
                  : () => Navigator.pop(ctx, true),
              child: const Text('确定'),
            ),
          ],
        ),
      ),
    );
    if (result != true || !mounted || !c.live(n)) return null;
    final w = chosen;
    return (
      title: value.trim(),
      scope: w == null
          ? null
          : HostWorkspaceRef(
              workspaceId: w.workspaceId,
              permissionVersion: w.permissionVersion,
              sessionToken: w.sessionToken!,
            ),
    );
  }

  Future<void> openFolder() async {
    final choose = widget.chooseFolder;
    if (choose == null ||
        _pickingFolder ||
        c.busy ||
        !await leave() ||
        !mounted ||
        c.hidden) {
      return;
    }
    final original = c.projectId;
    setState(() => _pickingFolder = true);
    try {
      final result = await choose();
      if (!mounted) return;
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted ||
          c.hidden ||
          c.busy ||
          c.projectId != original ||
          PersonalNavigation.current(context) != PersonalSection.studio) {
        return;
      }
      if (result.error case final message?) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(message)));
        return;
      }
      final folder = result.folder;
      if (folder == null || !scopes.contains(folder) || dirty) return;
      if (linkedFolder == folder &&
          c.projects
                  .where(
                    (p) => p.workspaceId == folder.workspaceId && !p.locked,
                  )
                  .length ==
              1) {
        setState(() => showList = false);
        return;
      }
      await c.refresh();
      if (!mounted ||
          c.hidden ||
          c.busy ||
          c.projectId != original ||
          dirty ||
          c.notice != null ||
          !scopes.contains(folder) ||
          PersonalNavigation.current(context) != PersonalSection.studio) {
        return;
      }
      final existing = c.projects
          .where((p) => p.workspaceId == folder.workspaceId && !p.locked)
          .toList();
      if (existing.length > 1) {
        final id = await showDialog<String>(
          context: context,
          builder: (context) => SimpleDialog(
            title: const Text('打开这个目录中的项目'),
            children: [
              for (final p in existing)
                SimpleDialogOption(
                  onPressed: () => Navigator.pop(context, p.id),
                  child: Text(p.title),
                ),
            ],
          ),
        );
        if (id == null ||
            !mounted ||
            c.hidden ||
            c.busy ||
            !scopes.contains(folder) ||
            c.projectId != original ||
            dirty) {
          return;
        }
        existing.removeWhere((p) => p.id != id);
      }
      if (existing.isNotEmpty && existing.first.id == c.projectId) {
        setState(() => showList = false);
        return;
      }
      final title =
          folder.displayPath.split('/').where((s) => s.isNotEmpty).lastOrNull ??
          '项目';
      cleanEditor();
      clearSearch();
      showList = false;
      activity = false;
      if (existing.isNotEmpty) {
        await c.choose(existing.first.id);
      } else {
        await c.addProject(
          String.fromCharCodes(title.runes.take(60)),
          HostWorkspaceRef(
            workspaceId: folder.workspaceId,
            permissionVersion: folder.permissionVersion,
            sessionToken: folder.sessionToken!,
          ),
        );
      }
      if (mounted && !c.hidden) editor.requestFocus();
    } finally {
      if (mounted) setState(() => _pickingFolder = false);
    }
  }

  Future<void> projectAction(String action) async {
    final p = c.project;
    if (c.busy || p == null) return;
    if (action == 'new') {
      if (!await leave() || !mounted) return;
      final result = await askTitle('新建项目', project: true);
      if (result == null) return;
      cleanEditor();
      clearSearch();
      showList = false;
      await c.addProject(result.title, result.scope);
    } else if (action == 'rename') {
      final result = await askTitle('重命名项目', initial: p.title);
      if (result != null) await c.editProject(p, action, result.title);
    } else if (action == 'delete') {
      if (!await confirm(
        '删除本机项目？',
        '此项目的全部会话、草稿、关联目标和备份密钥将永久删除。无法再恢复这些备份。目录文件不受影响。已提交的设备计划需另行取消。',
        '删除项目',
      )) {
        return;
      }
      cleanEditor();
      clearSearch();
      await c.editProject(p, action);
    } else {
      await c.editProject(p, action);
    }
  }

  Future<void> sessionAction(String action) async {
    final h = c.room?.head;
    if (c.busy || h == null) return;
    if (action == 'rename') {
      final result = await askTitle('重命名会话', initial: h.title);
      if (result != null) await c.change(h, action, result.title);
      return;
    }
    if (action == 'clear_pending') {
      if (!await confirm(
        '保留问题并解除待核对状态？',
        '原请求未取得完整回答。本次只恢复可编辑草稿，不会自动发送。',
        '恢复草稿',
      )) {
        return;
      }
    }
    if (action == 'delete') {
      if (!await confirm(
        '永久删除这条会话？',
        '会话、草稿、关联目标和备份密钥将永久删除。已创建的独立分支和恢复副本仍保留。已提交的设备计划需另行取消。',
        '删除会话',
      )) {
        return;
      }
      cleanEditor();
    }
    if ((action == 'archive' || action == 'restore') &&
        (!await leave() || !mounted)) {
      return;
    }
    await c.change(h, action);
    if (mounted && c.room == null) setState(() => showList = true);
  }

  Future<void> editBranch(int index, String text) async {
    if (c.busy || !await leave() || !mounted || c.hidden) return;
    final old = c.room!.head.id;
    clearSearch();
    await c.branch(index);
    if (!mounted || c.hidden || c.room == null || c.room!.head.id == old) {
      return;
    }
    setState(() {
      _selectedIntent = null;
      draft.text = text;
      draft.selection = TextSelection.collapsed(offset: text.length);
    });
    editor.requestFocus();
  }

  void focusSearch() {
    if (c.busy || c.hidden) return;
    setState(() {
      showList = true;
      activity = false;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) finder.requestFocus();
    });
  }

  @override
  Widget build(BuildContext context) {
    if (c.hidden) return const SizedBox.shrink();
    if (widget.projectDesk case final desk?) {
      return SingleChildScrollView(
        primary: false,
        padding: const EdgeInsets.symmetric(vertical: 10),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 980),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(Icons.folder_open_rounded, color: colors.primary),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        c.project?.title ?? '当前项目',
                        style: Theme.of(context).textTheme.titleLarge,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                SelectableText(
                  scopes
                          .where((w) => w.workspaceId == c.project?.workspaceId)
                          .firstOrNull
                          ?.displayPath ??
                      '',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                const Divider(height: 26),
                desk,
              ],
            ),
          ),
        ),
      );
    }
    return Focus(
      skipTraversal: true,
      child: LayoutBuilder(
        builder: (context, size) {
          final split =
              size.maxWidth >= 640 &&
              MediaQuery.textScalerOf(context).scale(14) <= 19;
          final wide =
              size.maxWidth >= 930 &&
              MediaQuery.textScalerOf(context).scale(14) <= 19;
          ProjectInput? currentInput() => c.busy || c.hidden
              ? null
              : projectInputFor(c.projectId, c.room, draft.text);
          Widget details() => StudioActivity(
            deliveryRevision: deliveryRevision,
            onDelivery: defaultTargetPlatform == TargetPlatform.macOS
                ? openDelivery
                : null,
            onRecoverSession: (item) => unawaited(recoverSession(item)),
            onRecoverTool: (item) => unawaited(recoverTool(item)),
            workspace: scopes
                .where((w) => w.workspaceId == c.project?.workspaceId)
                .firstOrNull,
            onProjectDesk: widget.onProjectDesk,
            projectInput: currentInput(),
            onProjectDraft: widget.onProjectDraft == null
                ? null
                : (request) {
                    if (!mounted ||
                        c.busy ||
                        c.hidden ||
                        request.handle != c.handle ||
                        c.projectId != request.project ||
                        c.project?.revision != request.revision ||
                        c.project?.locked != false ||
                        !scopes.contains(request.workspace) ||
                        (request.text.isNotEmpty &&
                            currentInput() !=
                                (text: request.text, origin: request.origin))) {
                      return;
                    }
                    widget.onProjectDraft!(request);
                  },
            toWorkspaceDraft: widget.toWorkspaceDraft,
            key: ValueKey((c.handle, c.projectId)),
            goalSession: widget.goalSession,
            missions: widget.missions,
            studio: c,
            agent: widget.agent,
            ready: connection != null,
            deviceLabel: remote == null ? null : deviceName,
            onTools: c.project?.locked == false ? projectTools : null,
            onSources: (!c.busy || c.savingEditor) && c.project?.locked == false
                ? openSources
                : null,
            coder: widget.coder,
            close: () => setState(() => activity = false),
          );
          if (activity && !wide) return details();
          return DecoratedBox(
            decoration: BoxDecoration(
              color: colors.surface,
              borderRadius: BorderRadius.circular(18),
              border: Border.all(color: colors.outlineVariant),
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(18),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (split || showList)
                    SizedBox(
                      width: split
                          ? (size.maxWidth * 0.31).clamp(222, 285)
                          : size.maxWidth,
                      child: library(!split),
                    ),
                  if (split) const VerticalDivider(width: 1),
                  if (split || !showList)
                    Expanded(
                      key: const ValueKey('studio-main'),
                      child: conversation(!split),
                    ),
                  if (activity) ...[
                    const VerticalDivider(width: 1),
                    SizedBox(width: 238, child: details()),
                  ],
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  bool shortcuts(KeyEvent event) {
    final keyboard = HardwareKeyboard.instance;
    if (!mounted ||
        c.hidden ||
        c.busy ||
        widget.projectDesk != null ||
        _pickingFolder ||
        event is! KeyDownEvent ||
        PersonalNavigation.current(context) != PersonalSection.studio ||
        ModalRoute.of(context)?.isCurrent != true ||
        !(keyboard.isControlPressed || keyboard.isMetaPressed) ||
        keyboard.isAltPressed ||
        keyboard.isShiftPressed) {
      return false;
    }
    if (_composing) return false;
    if (event.logicalKey == LogicalKeyboardKey.keyF) {
      focusSearch();
      return true;
    }
    if (event.logicalKey == LogicalKeyboardKey.keyN) {
      unawaited(create());
      return true;
    }
    if (event.logicalKey == LogicalKeyboardKey.enter && editor.hasFocus) {
      unawaited(compose(true));
      return true;
    }
    return false;
  }

  Widget library(bool compact) {
    final p = c.project;
    return ColoredBox(
      color: colors.surfaceContainerLow,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 14, 12, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: PopupMenuButton<String>(
                    key: const ValueKey('studio-projects'),
                    tooltip: '切换项目',
                    enabled: !c.busy && p != null,
                    onSelected: (id) async {
                      if (id == 'folder') {
                        await openFolder();
                        return;
                      }
                      if (id == 'new') {
                        await projectAction(id);
                        return;
                      }
                      if (id == c.projectId ||
                          !await leave() ||
                          !mounted ||
                          c.hidden) {
                        return;
                      }
                      cleanEditor();
                      clearSearch();
                      await c.choose(id);
                    },
                    itemBuilder: (_) => [
                      for (final item in c.projects)
                        PopupMenuItem(
                          value: item.id,
                          child: Row(
                            children: [
                              Icon(
                                item.locked
                                    ? Icons.lock_outline
                                    : item.pinned
                                    ? Icons.push_pin_outlined
                                    : Icons.folder_outlined,
                                size: 18,
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Text(
                                  item.locked
                                      ? '${item.title} · ${item.id.substring(0, 6)}'
                                      : item.title,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              if (!item.locked) Text('${item.sessions}'),
                            ],
                          ),
                        ),
                      const PopupMenuDivider(),
                      if (widget.chooseFolder != null)
                        const PopupMenuItem(
                          value: 'folder',
                          child: Text('打开文件夹'),
                        ),
                      const PopupMenuItem(value: 'new', child: Text('＋ 新建项目')),
                    ],
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 10),
                      child: Row(
                        children: [
                          Icon(
                            p?.locked == true
                                ? Icons.lock_outline
                                : Icons.folder_open_rounded,
                            color: colors.primary,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              p?.title ?? '项目',
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).textTheme.titleMedium,
                            ),
                          ),
                          const Icon(Icons.expand_more, size: 18),
                        ],
                      ),
                    ),
                  ),
                ),
                if (p != null && p.id != 'personal')
                  PopupMenuButton<String>(
                    tooltip: '管理项目',
                    enabled: !c.busy,
                    onSelected: projectAction,
                    itemBuilder: (_) => [
                      if (!p.locked) ...[
                        const PopupMenuItem(
                          value: 'rename',
                          child: Text('重命名项目'),
                        ),
                        PopupMenuItem(
                          value: p.pinned ? 'unpin' : 'pin',
                          child: Text(p.pinned ? '取消置顶' : '置顶项目'),
                        ),
                      ],
                      const PopupMenuItem(value: 'delete', child: Text('删除项目')),
                    ],
                  )
                else
                  IconButton(
                    key: const ValueKey('studio-add-project'),
                    tooltip: '新建项目',
                    onPressed: c.busy ? null : () => projectAction('new'),
                    icon: const Icon(
                      Icons.create_new_folder_outlined,
                      size: 20,
                    ),
                  ),
              ],
            ),
            if (p?.locked == true) ...[
              const Text('请在工作区重新授权原目录。已撤销的目录无法恢复原会话。'),
              TextButton(
                onPressed: () => PersonalNavigation.jumpTo(
                  context,
                  PersonalSection.workspace,
                ),
                child: const Text('管理授权'),
              ),
            ] else ...[
              const SizedBox(height: 6),
              FilledButton.icon(
                key: const ValueKey('studio-new'),
                onPressed: c.busy || p == null ? null : create,
                icon: const Icon(Icons.add, size: 19),
                label: const Text('新建会话'),
              ),
              const SizedBox(height: 12),
              TextField(
                key: const ValueKey('studio-search'),
                controller: search,
                focusNode: finder,
                enabled: !c.busy,
                decoration: InputDecoration(
                  hintText: '搜索标题和消息',
                  isDense: true,
                  filled: true,
                  fillColor: colors.surface,
                  prefixIcon: const Icon(Icons.search, size: 19),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(11),
                    borderSide: BorderSide.none,
                  ),
                ),
                onChanged: (s) {
                  debounce?.cancel();
                  debounce = Timer(
                    const Duration(milliseconds: 180),
                    () => c.search(s),
                  );
                },
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      c.archived ? '归档会话' : '最近会话',
                      style: Theme.of(context).textTheme.labelLarge,
                    ),
                  ),
                  IconButton(
                    tooltip: c.archived ? '返回最近会话' : '查看归档',
                    onPressed: c.busy
                        ? null
                        : () => c.archiveFilter(!c.archived),
                    icon: Icon(
                      c.archived ? Icons.history : Icons.inventory_2_outlined,
                      size: 18,
                    ),
                  ),
                ],
              ),
              Expanded(
                child: c.sessions.isEmpty
                    ? Padding(
                        padding: const EdgeInsets.only(top: 16),
                        child: Text(
                          c.query.isEmpty ? '暂无会话' : '没有匹配的会话',
                          textAlign: TextAlign.center,
                          style: TextStyle(color: colors.onSurfaceVariant),
                        ),
                      )
                    : ListView.builder(
                        itemCount: c.sessions.length,
                        itemBuilder: (context, index) {
                          final item = c.sessions[index];
                          final active = item.id == c.room?.head.id;
                          final date = DateTime.fromMillisecondsSinceEpoch(
                            int.parse(item.updatedUnix) * 1000,
                          );
                          return Padding(
                            padding: const EdgeInsets.only(bottom: 4),
                            child: Material(
                              borderRadius: BorderRadius.circular(12),
                              color: active
                                  ? colors.primaryContainer
                                  : Colors.transparent,
                              child: InkWell(
                                key: ValueKey('studio-row-${item.id}'),
                                borderRadius: BorderRadius.circular(12),
                                onTap: c.busy ? null : () => open(item.id),
                                child: Padding(
                                  padding: const EdgeInsets.all(11),
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Row(
                                        children: [
                                          if (item.pinned)
                                            const Icon(
                                              Icons.push_pin,
                                              size: 14,
                                            ),
                                          Expanded(
                                            child: Text(
                                              item.title,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                fontWeight: active
                                                    ? FontWeight.w600
                                                    : FontWeight.w500,
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                      const SizedBox(height: 5),
                                      Text(
                                        '${date.month}/${date.day}  ·  ${item.turnCount} 轮${item.unconfirmed
                                            ? "  ·  待核对"
                                            : item.hasDraft
                                            ? "  ·  草稿"
                                            : ""}',
                                        style: Theme.of(context)
                                            .textTheme
                                            .bodySmall,
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          );
                        },
                      ),
              ),
            ],
            if (compact)
              TextButton(
                onPressed: () => setState(() => showList = false),
                child: const Text('返回对话'),
              ),
          ],
        ),
      ),
    );
  }

  Widget conversation(bool compact) {
    final background = activeJob;
    final h = c.room?.head;
    final rows = c.room?.turns ?? const <StudioTurn>[];
    final locked = c.project?.locked == true;
    final linked = scopes
        .where((w) => w.workspaceId == c.project?.workspaceId)
        .firstOrNull;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
          child: Row(
            children: [
              if (compact)
                IconButton(
                  tooltip: '项目与会话列表',
                  onPressed: () => setState(() => showList = true),
                  icon: const Icon(Icons.view_sidebar_outlined),
                ),
              Expanded(
                child: Text(
                  h?.title ?? (compact ? c.project?.title : null) ?? '新会话',
                  style: Theme.of(context).textTheme.titleMedium,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (compact)
                IconButton(
                  tooltip: '新建会话',
                  icon: const Icon(Icons.add_comment_outlined),
                  onPressed: c.busy || locked ? null : create,
                ),
              if (defaultTargetPlatform == TargetPlatform.macOS &&
                  !locked &&
                  !c.hidden &&
                  !c.sending &&
                  c.project != null &&
                  h != null &&
                  !h.archived &&
                  (c.project!.workspaceId == null || linkedFolder != null) &&
                  PersonalNavigation.current(context) == PersonalSection.studio)
                SessionSalesButton(
                  key: ValueKey((
                    c.handle,
                    toolScope(c.project!, h),
                    salesRevision,
                  )),
                  handle: c.handle,
                  scope: toolScope(c.project!, h),
                  open: c.busy || _dispatching || h.unconfirmed
                      ? null
                      : () => extra('sales-history'),
                ),
              IconButton(
                key: const ValueKey('studio-background'),
                tooltip: '后台任务',
                onPressed: c.busy || _dispatching ? null : openQueue,
                icon: Badge.count(
                  count: queue.pending,
                  isLabelVisible: queue.pending > 0,
                  child: const Icon(Icons.playlist_play_outlined),
                ),
              ),
              if (linked != null && !locked && widget.onProjectDesk != null)
                headerAction(
                  'studio-project-desk',
                  validProjectInput(draft.text) && widget.onProjectDraft != null
                      ? '带入编程'
                      : '测试与编程',
                  Icons.code,
                  compact,
                  c.busy ? null : () => enterDesk(linked),
                ),
              headerAction(
                'studio-activity',
                activity ? '收起进度' : '任务进度',
                activity
                    ? Icons.view_sidebar_rounded
                    : Icons.view_sidebar_outlined,
                compact,
                _toggleActivity,
              ),
              if (h != null)
                PopupMenuButton<String>(
                  key: const ValueKey('studio-more'),
                  enabled: !c.busy,
                  tooltip: '会话操作',
                  onSelected: sessionAction,
                  itemBuilder: (_) => [
                    const PopupMenuItem(value: 'rename', child: Text('重命名会话')),
                    PopupMenuItem(
                      value: h.pinned ? 'unpin' : 'pin',
                      child: Text(h.pinned ? '取消置顶' : '置顶会话'),
                    ),
                    PopupMenuItem(
                      value: h.archived ? 'restore' : 'archive',
                      child: Text(h.archived ? '移出归档' : '归档会话'),
                    ),
                    const PopupMenuItem(value: 'delete', child: Text('删除会话')),
                  ],
                ),
            ],
          ),
        ),
        const Divider(height: 1),
        if (!activity &&
            !c.hidden &&
            !locked &&
            !c.sending &&
            h != null &&
            !h.archived &&
            c.project != null &&
            defaultTargetPlatform == TargetPlatform.macOS &&
            PersonalNavigation.current(context) == PersonalSection.studio)
          StudioServiceStrip(
            key: ValueKey((
              'service',
              c.handle,
              c.project!.revision,
              h.id,
              h.revision,
              serviceRevision,
            )),
            host: c.handle,
            project: c.project!,
            head: h,
            resume: c.busy || dirty || _dispatching || _pickingFolder
                ? null
                : recoverTool,
            open: c.busy || _dispatching || _pickingFolder
                ? null
                : openServiceTask,
          ),
        if (!activity &&
            !c.hidden &&
            !locked &&
            !c.sending &&
            h != null &&
            !h.archived &&
            c.project != null &&
            widget.goalSession != null &&
            PersonalNavigation.current(context) == PersonalSection.studio)
          StudioGoalStrip(
            key: ValueKey((
              c.handle,
              c.projectId,
              c.project!.revision,
              h.id,
              h.revision,
              widget.goalSession,
            )),
            host: c.handle,
            project: c.project!,
            head: h,
            session: widget.goalSession!,
            enabled: !c.busy && !_dispatching && !_pickingFolder,
          ),
        if (!activity &&
            !c.hidden &&
            !locked &&
            !c.sending &&
            h != null &&
            !h.archived &&
            widget.goalSession != null &&
            widget.missions != null &&
            widget.missions!.handle == c.handle &&
            PersonalNavigation.current(context) == PersonalSection.studio)
          StudioMissionStrip(
            session: widget.goalSession!,
            driver: widget.missions!,
            head: h,
            enabled: !c.busy && !_dispatching && !_pickingFolder,
          ),
        if (!activity && linked != null && !locked && widget.agent != null)
          ListenableBuilder(
            listenable: widget.agent!,
            builder: (context, _) {
              final run = widget.agent!.view;
              if (run == null ||
                  run.workspaceId != linked.workspaceId ||
                  c.hidden ||
                  !scopes.contains(linked) ||
                  (run.pending.isEmpty &&
                      const {'completed', 'cancelled'}.contains(run.phase))) {
                return const SizedBox.shrink();
              }
              return Material(
                color: colors.surfaceContainerLow,
                child: ListTile(
                  dense: true,
                  key: const ValueKey('studio-active-task'),
                  leading: Icon(
                    run.pending.isEmpty
                        ? Icons.pending_actions
                        : Icons.fact_check_outlined,
                  ),
                  title: Text(
                    '工作区任务 · ${phaseLabel(run.phase)} · ${run.steps} 步',
                  ),
                  subtitle: run.pending.isEmpty
                      ? null
                      : Text('待批准 ${run.pending.length} 项'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: _toggleActivity,
                ),
              );
            },
          ),
        if (c.busy && !c.savingEditor)
          const LinearProgressIndicator(minHeight: 2),
        Expanded(
          child: locked
              ? const Center(child: Text('项目已锁定'))
              : choosing &&
                    (!c.busy || c.savingEditor) &&
                    h?.archived != true &&
                    h?.unconfirmed != true
              ? Material(
                  type: MaterialType.transparency,
                  child: ContextPicker(
                    turns: rows,
                    draft: draft.text,
                    options: choices,
                    remote: remote != null,
                    onUpdate: _updateChoices,
                    onSources: c.busy ? null : openSources,
                    onClose: () => setState(() => choosing = false),
                  ),
                )
              : rows.isEmpty && !c.sending
              ? welcome()
              : ListView.builder(
                  key: ValueKey(h?.id),
                  controller: scroll,
                  padding: const EdgeInsets.symmetric(
                    vertical: 14,
                    horizontal: 18,
                  ),
                  itemCount: rows.length + (c.sending ? 1 : 0),
                  itemBuilder: (context, index) {
                    if (index == rows.length) {
                      return Column(
                        key: const ValueKey('studio-generating'),
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (c.pendingQuestion.isNotEmpty)
                            Align(
                              alignment: Alignment.centerRight,
                              child: Container(
                                margin: const EdgeInsets.only(
                                  left: 26,
                                  bottom: 16,
                                ),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 15,
                                  vertical: 11,
                                ),
                                decoration: BoxDecoration(
                                  color: colors.primaryContainer,
                                  borderRadius: BorderRadius.circular(16),
                                ),
                                child: Text(c.pendingQuestion),
                              ),
                            ),
                          Row(
                            children: [
                              Icon(
                                Icons.auto_awesome_rounded,
                                color: colors.primary,
                                size: 17,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  c.stopping
                                      ? '正在停止…'
                                      : c.reconnectingDevice
                                      ? '连接中断，正在查询原任务，不会重发…'
                                      : c.preview.isEmpty
                                      ? (c.deviceTurn
                                            ? (c.waitingForGpu
                                                  ? '等待显卡释放，最多 30 秒…'
                                                  : '正在等待设备回答…')
                                            : '正在等待本机模型…')
                                      : '生成中 · 未保存',
                                  style: Theme.of(context).textTheme.labelLarge,
                                ),
                              ),
                            ],
                          ),
                          if (c.preview.isNotEmpty)
                            Padding(
                              padding: const EdgeInsets.symmetric(vertical: 10),
                              child: Text(
                                c.preview,
                                key: const ValueKey('studio-live-prefix'),
                                style: Theme.of(context).textTheme.bodyLarge
                                    ?.copyWith(height: 1.55),
                              ),
                            ),
                        ],
                      );
                    }
                    final t = rows[index];
                    final lesson =
                        widget.stageLesson != null &&
                            c.project?.workspaceId == null &&
                            !locked &&
                            !c.sending &&
                            !c.hidden &&
                            c.room != null
                        ? SessionLesson.from(c.room!, index)
                        : null;
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Align(
                          alignment: Alignment.centerRight,
                          child: Container(
                            margin: const EdgeInsets.only(left: 26, bottom: 16),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 15,
                              vertical: 11,
                            ),
                            decoration: BoxDecoration(
                              color: colors.primaryContainer,
                              borderRadius: BorderRadius.circular(16),
                            ),
                            child: SelectableText(t.question),
                          ),
                        ),
                        Row(
                          children: [
                            Icon(
                              Icons.auto_awesome_rounded,
                              color: colors.primary,
                              size: 17,
                            ),
                            const SizedBox(width: 7),
                            const Expanded(
                              child: Text(
                                'Orange',
                                style: TextStyle(fontWeight: FontWeight.w600),
                              ),
                            ),
                            if (lesson != null)
                              IconButton(
                                key: ValueKey('studio-lesson-$index'),
                                tooltip: '提炼为个人记忆草稿',
                                onPressed: c.busy
                                    ? null
                                    : () => reviewLesson(lesson),
                                icon: const Icon(
                                  Icons.bookmark_add_outlined,
                                  size: 17,
                                ),
                              ),
                            IconButton(
                              tooltip: '编辑问题并另开会话',
                              onPressed: c.busy
                                  ? null
                                  : () => editBranch(index, t.question),
                              icon: const Icon(Icons.edit_outlined, size: 17),
                            ),
                            IconButton(
                              tooltip: '复制回答',
                              icon: const Icon(Icons.copy_outlined, size: 17),
                              onPressed: () => copyText(context, t.answer),
                            ),
                            IconButton(
                              tooltip: '从此处新建分支',
                              icon: const Icon(
                                Icons.call_split_rounded,
                                size: 18,
                              ),
                              onPressed: c.busy
                                  ? null
                                  : () async {
                                      if (await leave() &&
                                          mounted &&
                                          !c.hidden) {
                                        clearSearch();
                                        await c.branch(index + 1);
                                      }
                                    },
                            ),
                          ],
                        ),
                        StudioMarkdown(t.answer),
                        if (t.usage case final usage?) TurnUsage(usage),
                        const SizedBox(height: 18),
                      ],
                    );
                  },
                ),
        ),
        if (c.notice != null)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
            child: Text(
              c.notice!,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: colors.primary),
            ),
          ),
        if (differentModel && !locked)
          TextButton.icon(
            key: const ValueKey('studio-new-model-session'),
            onPressed: c.busy ? null : create,
            icon: const Icon(Icons.add_comment_outlined),
            label: Text('此会话绑定其他模型。用$modelLabel 新建空白会话'),
          ),
        if (background == null &&
            c.room?.pendingPeer != null &&
            !c.sending &&
            !locked)
          FilledButton.tonalIcon(
            onPressed: c.busy ? null : c.resumeDevice,
            icon: const Icon(Icons.sync),
            label: const Text('查询原设备回答'),
          ),
        if (background != null && !locked)
          ConversationJob(
            queue: queue,
            job: background,
            enabled: !c.busy && !c.hidden && !_dispatching,
            open: openQueue,
          )
        else if (h?.unconfirmed == true && !c.sending)
          TextButton(
            onPressed: c.busy ? null : () => sessionAction('clear_pending'),
            child: const Text('上次结果未确认 · 恢复草稿'),
          )
        else if (h?.archived == true)
          TextButton(
            onPressed: c.busy ? null : () => sessionAction('restore'),
            child: const Text('移出归档后继续'),
          )
        else if (!locked) ...[
          if (remote != null && !c.sending && modelNeed(draft.text).localOnly)
            TextButton.icon(
              key: const ValueKey('studio-local-only'),
              icon: const Icon(Icons.lock_outline),
              onPressed: c.busy || _dispatching ? null : chooseModel,
              label: const Text('本轮或引用含本机标记或疑似凭据，选择本机模型'),
            )
          else if ((_unavailable || _wrongProfile) && !c.sending)
            TextButton.icon(
              icon: const Icon(Icons.link_off),
              onPressed: c.busy ? null : chooseModel,
              label: Text(
                _unavailable ? '原设备已断开，请重新选择模型' : '此会话使用其他本机模型，请切回原模型',
              ),
            )
          else if (remote != null && !c.sending && _path == null)
            TextButton.icon(
              icon: const Icon(Icons.route_outlined),
              onPressed: _readingPath || c.busy ? null : chooseModel,
              label: Text(_readingPath ? '正在核对设备路径…' : '设备网络授权待核对，请重新选择模型'),
            )
          else if (remote != null && !c.sending)
            Text(
              '${choices.plan(turns, draft.text).selection.ordinals.isEmpty ? "仅发送本条" : "包含已选历史"} · ${_path!.label} · 配对地址 ${remote!.endpoint}',
              key: const ValueKey('studio-approved-path'),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodySmall,
            )
          else if (connection == null &&
              !c.sending &&
              widget.localModel != null)
            modelPrompt(widget.localModel!),
          if (!c.sending &&
              (draft.text.isNotEmpty ||
                  c.savingEditor ||
                  (remote == null && turns.isNotEmpty)))
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 2),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      c.savingEditor
                          ? '正在保存…'
                          : dirty
                          ? '草稿未保存'
                          : draft.text.isNotEmpty
                          ? '草稿已保存在本机'
                          : '引用 ${choices.plan(turns, draft.text).selection.ordinals.length} 轮 · 本机会话',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ),
                  if (remote == null &&
                      draft.text.isNotEmpty &&
                      turns.isNotEmpty)
                    Text(
                      '引用 ${choices.plan(turns, draft.text).selection.ordinals.length} 轮',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  if (choices.pins.isNotEmpty)
                    Tooltip(
                      message: '优先引用第 ${choices.pins.join("、")} 轮',
                      child: const Icon(Icons.push_pin, size: 16),
                    ),
                  if (widget.goalSession != null && draft.text.isNotEmpty)
                    Flexible(
                      child: StudioTaskShortcut(
                        draft: draft,
                        selected: _selectedIntent,
                        enabled: () => _canPlan,
                        onPreview: previewTask,
                      ),
                    ),
                  if (dirty && !c.savingEditor)
                    TextButton(
                      key: const ValueKey('studio-save'),
                      onPressed:
                          _composing ||
                              c.busy ||
                              (differentModel && c.room?.modelId == null)
                          ? null
                          : () => compose(false),
                      style: TextButton.styleFrom(
                        minimumSize: const Size(40, 26),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                      ),
                      child: const Text('保存'),
                    ),
                ],
              ),
            ),
          composer(),
        ],
      ],
    );
  }

  Widget modelPrompt(ModelController model) {
    final view = model.view;
    final file = view?.modelName;
    final known =
        file == ModelController.generalFile ||
        file == ModelController.coderFile;
    final uncertain =
        model.error != null || view?.failure != null || model.startUnconfirmed;
    final canStart =
        !uncertain && known && model.canStart && view?.phase != 'ready';
    final retry = !inspecting && model.readyForStudio;
    final (message, action) = switch (model) {
      ModelController(stopping: true) => ('正在停止本地模型…', null),
      ModelController(starting: true) => ('正在启动$modelLabel…', null),
      ModelController(importing: true) => ('正在导入$modelLabel…', '查看进度'),
      ModelController(downloading: true) => ('正在下载$modelLabel…', '查看进度'),
      _ when model.busy || inspecting => ('正在核对本地模型…', null),
      _ when retry => ('未能连接$modelLabel', '重新连接'),
      _ when uncertain => ('本地模型状态待确认', '检查模型'),
      _ when model.canInstall => ('$modelLabel 尚未导入', '配置模型'),
      _ when canStart => ('$modelLabel 未启动', '启动本地模型'),
      _ => ('本地模型暂不可用', '检查模型'),
    };
    Future<void> act() async {
      if (c.busy || c.hidden || model != widget.localModel) return;
      if (canStart) {
        // Bind this click to the displayed local file. Never submit a draft.
        if (!model.canStart ||
            model.view?.modelName != file ||
            model.startUnconfirmed ||
            model.error != null ||
            model.view?.failure != null) {
          return;
        }
        try {
          await model.start();
        } catch (_) {
          // The controller publishes failure details on the model page.
          if (mounted && !c.hidden) {
            ScaffoldMessenger.maybeOf(context)?.showSnackBar(
              const SnackBar(content: Text('启动未成功，请在模型设置中核对状态。')),
            );
          }
        }
      } else if (retry) {
        if (!model.readyForStudio || inspecting) return;
        setState(() => inspecting = true);
        await inspectModel();
      } else {
        PersonalNavigation.jumpTo(context, PersonalSection.models);
      }
    }

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Row(
        children: [
          Icon(Icons.memory_outlined, size: 18, color: colors.onSurfaceVariant),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodyMedium,
            ),
          ),
          if (action != null)
            TextButton(
              key: const ValueKey('studio-model-action'),
              onPressed: c.busy ? null : act,
              child: Text(action),
            ),
        ],
      ),
    );
  }

  Widget headerAction(
    String id,
    String title,
    IconData icon,
    bool compact,
    VoidCallback? action,
  ) {
    final narrow =
        compact ||
        MediaQuery.sizeOf(context).width < 920 ||
        MediaQuery.textScalerOf(context).scale(14) > 18;
    if (narrow) {
      return IconButton(
        key: ValueKey(id),
        tooltip: title,
        icon: Icon(icon, size: 20),
        onPressed: action,
      );
    }
    return TextButton.icon(
      key: ValueKey(id),
      icon: Icon(icon, size: 18),
      label: Text(title),
      onPressed: action,
    );
  }

  WorkspaceView? get linkedFolder => c.project?.locked == false
      ? scopes.where((w) => w.workspaceId == c.project?.workspaceId).firstOrNull
      : null;

  Widget welcome() {
    final linked = linkedFolder;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              linked == null
                  ? Icons.bubble_chart_rounded
                  : Icons.folder_open_rounded,
              color: const Color(0xffec7131),
              size: 48,
            ),
            const SizedBox(height: 16),
            Text(
              linked == null ? '今天想一起做什么？' : '在 ${c.project!.title} 中开始',
              textAlign: TextAlign.center,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.headlineSmall
                  ?.copyWith(fontWeight: FontWeight.w600, letterSpacing: -.6),
            ),
            const SizedBox(height: 8),
            Text(
              linked == null ? '直接提问，或打开文件夹开始项目。' : '可以提问、查看项目文件，或在本机测试修改。',
              textAlign: TextAlign.center,
              style: TextStyle(color: colors.onSurfaceVariant),
            ),
            const SizedBox(height: 20),
            Wrap(
              spacing: 9,
              runSpacing: 7,
              alignment: WrapAlignment.center,
              children: [
                if (linked == null && widget.chooseFolder != null)
                  ActionChip(
                    key: const ValueKey('studio-folder'),
                    avatar: const Icon(
                      Icons.create_new_folder_outlined,
                      size: 18,
                    ),
                    label: Text(_pickingFolder ? '正在打开…' : '打开文件夹'),
                    onPressed: c.busy || _pickingFolder ? null : openFolder,
                  ),
                if (linked != null)
                  ActionChip(
                    avatar: const Icon(Icons.folder_outlined, size: 18),
                    label: const Text('查看项目文件'),
                    onPressed: c.busy ? null : openSources,
                  ),
                if (c.project?.locked == false)
                  ActionChip(
                    key: const ValueKey('welcome-research'),
                    avatar: const Icon(Icons.travel_explore, size: 18),
                    label: const Text('文档与网页'),
                    onPressed: c.busy ? null : () => extra('research'),
                  ),
                if (widget.missions != null && widget.goalSession != null)
                  ActionChip(
                    key: const ValueKey('welcome-goal'),
                    avatar: const Icon(Icons.account_tree_outlined, size: 18),
                    label: const Text('规划任务'),
                    onPressed: c.busy ? null : () => extra('goal'),
                  ),
                ActionChip(
                  avatar: const Icon(Icons.forum_outlined, size: 18),
                  label: const Text('临时对话'),
                  onPressed: c.busy
                      ? null
                      : () => PersonalNavigation.jumpTo(
                          context,
                          PersonalSection.chat,
                        ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  bool get _canPlan =>
      widget.goalSession?.matches(c.handle) == true &&
      c.project?.locked == false &&
      c.room?.head.unconfirmed != true &&
      c.room?.head.archived != true &&
      activeJob == null &&
      !c.hidden &&
      !_dispatching &&
      !c.busy &&
      !_pickingFolder &&
      !_composing;

  Future<void> previewTask() async {
    final session = widget.goalSession;
    final text = draft.text;
    if (session == null || text.trim().isEmpty) {
      PersonalNavigation.jumpTo(context, PersonalSection.goal);
      return;
    }
    if (!_canPlan) return;
    void notify(String message) {
      if (mounted && !c.hidden) {
        ScaffoldMessenger.maybeOf(context)
            ?.showSnackBar(SnackBar(content: Text(message)));
      }
    }

    if (modelNeed(text).localOnly) {
      notify('当前输入或关联历史受仅本机保护，已保留在原会话。');
      return;
    }
    final origin = c.projectId;
    final handle = c.handle;
    setState(() => _dispatching = true);
    try {
      if (!await _saveEditor() ||
          !mounted ||
          c.hidden ||
          c.busy ||
          c.projectId != origin ||
          c.room == null ||
          c.project == null ||
          draft.text != text ||
          dirty ||
          !session.matches(handle) ||
          PersonalNavigation.current(context) != PersonalSection.studio) {
        return;
      }
      final generation = c.generation,
          project = c.project!,
          head = c.room!.head;
      final folder = linkedFolder;
      bool current() =>
          mounted &&
          c.live(generation) &&
          !c.busy &&
          activeJob == null &&
          session == widget.goalSession &&
          session.matches(handle) &&
          c.handle == handle &&
          c.project == project &&
          !project.locked &&
          (project.workspaceId == null || folder != null) &&
          folder == linkedFolder &&
          c.room?.head == head &&
          !head.unconfirmed &&
          !head.archived &&
          !dirty &&
          draft.text == text &&
          !modelNeed(text).localOnly;
      if (!current()) return;
      GoalSummary? linked;
      coop.MissionSummary? collaboration;
      coop.MissionPlan? proposal;
      StudioServiceLink? service;
      try {
        final goals = await listStudioTextGoals(
          handle: handle,
          projectId: project.id,
          projectRevision: project.revision,
          sessionId: head.id,
        );
        linked = goals
            .where((item) => item.origin?.sessionRevision == head.revision)
            .firstOrNull;
        if (defaultTargetPlatform == TargetPlatform.macOS && current()) {
          final tasks = await studioServiceJobs(
            handle: handle,
            projectId: project.id,
            projectRevision: project.revision,
            sessionId: head.id,
          );
          service = tasks.where((t) => t.sameInput).firstOrNull;
        }
      } catch (_) {
        notify('无法核对会话版本或已有目标，请重新打开原会话。');
        return;
      }
      if (!mounted ||
          !current() ||
          PersonalNavigation.current(context) != PersonalSection.studio) {
        return;
      }
      final driver = widget.missions;
      if (driver != null &&
          driver.handle == handle &&
          driver.visible &&
          utf8.encode(text.trim()).length <= 600) {
        try {
          final records = await coop.listStudioMissions(
            handle: handle,
            projectId: project.id,
            projectRevision: project.revision,
            sessionId: head.id,
          );
          collaboration = records
              .where((m) => m.origin?.sessionRevision == head.revision)
              .firstOrNull;
          if (collaboration == null && current()) {
            proposal = await coop.suggestMissionGraph(
              objective: text.trim(),
              requiredText: '结论',
              codex: false,
            );
          }
        } catch (_) {
          notify('暂时无法核对协作分工，其余任务入口仍可使用。');
        }
      }
      if (!mounted ||
          !current() ||
          PersonalNavigation.current(context) != PersonalSection.studio) {
        return;
      }
      final route = DialogRoute<TaskSelection>(
        context: context,
        builder: (_) => TaskPreview(
          text: text,
          selected: _selectedIntent,
          onIntentChanged: (next) {
            if (current()) setState(() => _selectedIntent = next);
          },
          loadTools: () => FlowInventory.read(handle, toolScope(project, head)),
          canRecall: widget.memoryAccess?.call() != null,
          localFiles: defaultTargetPlatform == TargetPlatform.macOS,
          localModel: connection?.modelId != null,
          readingModel: isOwnedNine(remote)
              ? ReadingModel.device
              : remote == null && !widget.coder && connection?.modelId != null
              ? ReadingModel.local
              : ReadingModel.none,
          linked: linked != null,
          mission: proposal,
          missionLinked: collaboration != null,
          serviceLinked: service != null,
          delegated: service?.isDelegation == true,
          occupied: session.draft != null,
          canUseService: defaultTargetPlatform == TargetPlatform.macOS,
          canAnalyzeSales: defaultTargetPlatform == TargetPlatform.macOS,
          canUseProject:
              folder != null &&
              widget.onProjectDraft != null &&
              validProjectInput(text),
        ),
      );
      bool closed = false;
      void close() {
        closed = true;
        scheduleMicrotask(() {
          if (route.isActive) route.navigator?.removeRoute(route);
        });
      }

      void onChange() {
        if (!current()) close();
      }

      final lifecycle = AppLifecycleListener(onInactive: close, onHide: close);
      c.addListener(onChange);
      TaskSelection? choice;
      try {
        choice = await Navigator.of(context).push(route);
      } finally {
        c.removeListener(onChange);
        lifecycle.dispose();
      }
      if (closed ||
          !mounted ||
          !current() ||
          PersonalNavigation.current(context) != PersonalSection.studio) {
        return;
      }
      if (choice == null) {
        editor.requestFocus();
        return;
      }
      // Verify both native revisions again. A project can be revoked or a
      // saved editor replaced without the foreground widget seeing a change.
      try {
        final saved = await openStudioSession(handle: handle, id: head.id);
        final projects = await studioProjects(handle: handle);
        if (saved.head != head ||
            saved.draft != text ||
            !projects.contains(project)) {
          _selectedIntent = null;
          notify('原会话或项目已变化，请刷新后重新预览。');
          return;
        }
      } catch (_) {
        notify('未能核对原草稿，请重新打开会话。');
        return;
      }
      if (!mounted ||
          !current() ||
          PersonalNavigation.current(context) != PersonalSection.studio) {
        return;
      }
      final selection = choice;
      switch (selection.destination) {
        case TaskDestinationChoice.recall:
          final access = widget.memoryAccess;
          if (access == null || access() == null || !current()) return;
          final identity =
              widget.gateway.codexPreview &&
                  remote == null &&
                  !widget.coder &&
                  !differentModel &&
                  !_wrongProfile
              ? connection?.modelId
              : null;
          await showDialog<void>(
            context: context,
            builder: (_) => ProjectRecallDialog(
              gateway: widget.gateway,
              project: project,
              access: access,
              current: () =>
                  current() &&
                  (identity == null ||
                      (remote == null && connection?.modelId == identity)),
              model: identity,
              protocol: choices.protocol,
              initialQuestion: text,
            ),
          );
        case TaskDestinationChoice.mission:
          if (driver == null || driver != widget.missions || !driver.visible) {
            return;
          }
          try {
            final entry =
                collaboration ??
                await coop.saveStudioMission(
                  handle: handle,
                  origin: GoalOrigin(
                    projectId: project.id,
                    projectRevision: project.revision,
                    sessionId: head.id,
                    sessionRevision: head.revision,
                  ),
                  plan: proposal!,
                );
            if (entry.origin?.sessionId != head.id ||
                entry.origin?.sessionRevision != head.revision ||
                entry.origin?.projectId != project.id) {
              throw StateError('mission origin changed');
            }
            await driver.browse();
            if (mounted &&
                current() &&
                PersonalNavigation.current(context) == PersonalSection.studio &&
                session.selectMission(handle, entry)) {
              PersonalNavigation.jumpTo(context, PersonalSection.goal);
            }
          } catch (e) {
            notify('未能打开协作，请重新预览以核对已有草稿。没有启动模型。');
          }
        case TaskDestinationChoice.flow:
          setState(() => _dispatching = false);
          await projectTools(flow: ToolFlowIntent.suggest(text));
        case TaskDestinationChoice.tools:
          setState(() => _dispatching = false);
          await projectTools();
        case TaskDestinationChoice.sales:
          setState(() => _dispatching = false);
          await extra('sales', salesRequest: text);
        case TaskDestinationChoice.linked:
          if (linked != null && session.select(handle, linked)) {
            PersonalNavigation.jumpTo(context, PersonalSection.goal);
          }
        case TaskDestinationChoice.text:
          if (!session.offerStudioInput(
            handle,
            () => current()
                ? (
                    text: text,
                    outline: selection.intent.outline,
                    origin: GoalOrigin(
                      projectId: project.id,
                      projectRevision: project.revision,
                      sessionId: head.id,
                      sessionRevision: head.revision,
                    ),
                  )
                : null,
          )) {
            notify('文本目标已有草稿，未覆盖。');
            return;
          }
          PersonalNavigation.jumpTo(context, PersonalSection.goal);
        case TaskDestinationChoice.existing:
          PersonalNavigation.jumpTo(context, PersonalSection.goal);
        case TaskDestinationChoice.project:
          if (folder != null && validProjectInput(text)) {
            await enterDesk(folder);
          }
        case TaskDestinationChoice.reader:
          setState(() => _dispatching = false);
          if (utf8.encode(text).length > 600) {
            await extra('research');
            return;
          }
          final source = workbenchInput(false);
          if (source == null || !current()) {
            notify('原草稿已不可用，请回到会话核对。');
            return;
          }
          await extra('research', readingQuestion: source);
        case TaskDestinationChoice.digest:
          setState(() => _dispatching = false);
          final draft = workbenchInput(false);
          if (draft == null || draft.count != 0 || !current()) {
            notify('原草稿已变化，请重新打开。');
            return;
          }
          final issue = await openIndependentService(
            context,
            current: current,
            digest: draft,
          );
          if (issue != null) notify(issue);
        case TaskDestinationChoice.delegate:
        case TaskDestinationChoice.service:
          setState(() => _dispatching = false);
          if (service != null) {
            await openServiceTask(service);
            return;
          }
          final issue = await openIndependentService(
            context,
            current: current,
            workbench: (history) => current() ? workbenchInput(history) : null,
            prepareDraft: true,
            missionDraft:
                selection.destination == TaskDestinationChoice.delegate
                ? text.trim()
                : null,
            studioHost: handle,
            source: serviceSource,
          );
          if (mounted) setState(() => serviceRevision++);
          if (issue != null) notify(issue);
      }
    } finally {
      if (mounted && _dispatching) setState(() => _dispatching = false);
    }
  }

  Future<void> extra(
    String action, {
    PersonalExcerpt? readingQuestion,
    String? salesRequest,
  }) async {
    if (c.busy || c.hidden || !mounted || _dispatching) return;
    final folder = linkedFolder;
    switch (action) {
      case 'local-only':
        if (activeJob != null ||
            c.room?.head.unconfirmed == true ||
            c.room?.head.archived == true ||
            c.project?.locked != false ||
            ModelNeed.marked(draft.text)) {
          return;
        }
        final next = ModelNeed.localMarker + draft.text;
        if (utf8.encode(next).length > 3000) {
          ScaffoldMessenger.of(context)
              .showSnackBar(const SnackBar(content: Text('草稿过长，未加标记。请先缩短内容。')));
          return;
        }
        setState(() {
          _selectedIntent = null;
          draft.value = TextEditingValue(
            text: next,
            selection: TextSelection.collapsed(offset: next.length),
          );
          if (remote == null) editingModel ??= connection?.modelId;
          _scheduleSave();
        });
        editor.requestFocus();
        return;
      case 'queue':
        await enqueue();
        return;
      case 'sales-history':
      case 'sales':
        final original = c.room?.head.id;
        if (defaultTargetPlatform != TargetPlatform.macOS ||
            c.room?.head.archived == true ||
            c.room?.head.unconfirmed == true) {
          return;
        }
        if (dirty && !await _saveEditor()) return;
        if (!mounted ||
            c.hidden ||
            c.busy ||
            dirty ||
            c.project?.locked != false ||
            (original != null && c.room?.head.id != original) ||
            (action == 'sales-history' && original == null) ||
            (salesRequest != null && c.room?.draft != salesRequest)) {
          return;
        }
        final project = c.project!,
            head = c.room?.head,
            handle = c.handle,
            version = c.generation;
        final workspace = linkedFolder;
        bool live() =>
            mounted &&
            c.live(version) &&
            c.handle == handle &&
            c.project == project &&
            c.room?.head == head &&
            linkedFolder == workspace &&
            (project.workspaceId == null || workspace != null);
        if (!live()) return;
        final showDelivery = await showDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (_) => SalesDesk(
            handle: handle,
            project: project,
            head: head,
            current: live,
            historyOnly: action == 'sales-history',
            request: salesRequest ?? '',
          ),
        );
        if (mounted) {
          setState(() {
            if (showDelivery == true && live()) activity = true;
            salesRevision++;
            deliveryRevision++;
          });
        }
        return;
      case 'research':
        if (_composing ||
            c.room?.head.archived == true ||
            c.room?.head.unconfirmed == true) {
          return;
        }
        final original = c.projectId;
        if (dirty && !await _saveEditor()) return;
        if (!mounted ||
            c.hidden ||
            c.busy ||
            c.projectId != original ||
            dirty) {
          return;
        }
        if (c.room == null) await c.newSession();
        if (!mounted ||
            c.hidden ||
            c.busy ||
            c.projectId != original ||
            dirty) {
          return;
        }
        final project = c.project;
        final head = c.room?.head;
        if (project == null ||
            project.locked ||
            head == null ||
            head.projectId != project.id ||
            head.archived ||
            head.unconfirmed) {
          return;
        }
        final readingDevice = remote;
        final model = remote == null && !widget.coder
            ? connection?.modelId
            : null;
        final handle = widget.gateway.handle;
        final showDelivery = await showDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (_) => ResearchDesk(
            gateway: widget.gateway,
            model: model,
            device: readingDevice,
            studioQuestion: readingQuestion,
            deliveryScope: toolScope(project, head),
            current: () =>
                mounted &&
                !c.hidden &&
                (readingQuestion?.current() ?? true) &&
                c.room?.head == head &&
                c.project == project &&
                remote == readingDevice &&
                widget.gateway.handle == handle &&
                (model == null ||
                    (remote == null && connection?.modelId == model)),
          ),
        );
        if (mounted) {
          setState(() {
            deliveryRevision++;
            if (showDelivery == true &&
                c.handle == handle &&
                c.project == project &&
                !c.hidden &&
                c.room?.head == head &&
                (readingQuestion?.current() ?? true)) {
              activity = true;
            }
          });
        }
      case 'sources':
        await openSources();
      case 'tools':
        await projectTools();
      case 'goal':
        await previewTask();
      case 'folder':
        await openFolder();
      case 'task':
        if (folder != null && widget.onTask != null) {
          if (!widget.onTask!(folder)) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('请先处理任务页中的草稿或正在运行的任务。')),
            );
          }
        } else {
          PersonalNavigation.jumpTo(context, PersonalSection.task);
        }
      case 'vision':
        if (remote == null) {
          await showDialog<void>(
            context: context,
            barrierDismissible: false,
            builder: (_) => VisionDialog(handle: widget.gateway.handle),
          );
        }
      case 'file':
        if (folder == null || remote != null || widget.coder) return;
        await showDialog<void>(
          context: context,
          barrierDismissible: false,
          builder: (_) => StudioAttachmentDialog(
            gateway: widget.gateway,
            projectId: c.projectId,
            scope: HostWorkspaceRef(
              workspaceId: folder.workspaceId,
              permissionVersion: folder.permissionVersion,
              sessionToken: folder.sessionToken!,
            ),
          ),
        );
    }
  }

  Widget extras() {
    final linked = linkedFolder;
    return PopupMenuButton<String>(
      key: const ValueKey('studio-add'),
      tooltip: '文件与更多操作',
      icon: const Icon(Icons.add_rounded),
      enabled: !c.busy && !_pickingFolder,
      onSelected: extra,
      itemBuilder: (_) => [
        for (final (id, title, icon) in [
          if (canSend && draft.text.trim().isNotEmpty)
            ('queue', '后台执行这一轮', Icons.playlist_add),
          if (!ModelNeed.marked(draft.text))
            ('local-only', '添加「仅本机」标记', Icons.lock_outline),
          if (widget.chooseFolder != null)
            ('folder', '打开文件夹', Icons.folder_open_outlined),
          if (remote == null && !widget.coder && linked != null)
            ('file', '引用项目文件', Icons.attach_file_rounded),
          if (remote == null) ('vision', '本机图片问答', Icons.image_outlined),
          if (c.project?.locked == false)
            ('research', '文档与网页', Icons.travel_explore),
          if (defaultTargetPlatform == TargetPlatform.macOS &&
              c.project?.locked == false &&
              c.room?.head.unconfirmed != true &&
              c.room?.head.archived != true)
            ('sales', '销售分析与报告', Icons.insights_outlined),
          ('sources', '项目摘要与引用', Icons.library_books_outlined),
          ('task', '工作区任务', Icons.task_alt_outlined),
          (
            'goal',
            draft.text.trim().isEmpty ? '规划目标' : '预览任务',
            Icons.flag_outlined,
          ),
          ('tools', '工具与扩展', Icons.handyman_outlined),
        ])
          PopupMenuItem(
            key: ValueKey(id == 'file' ? 'studio-attach' : 'studio-extra-$id'),
            value: id,
            child: Row(
              children: [
                Icon(icon, size: 19),
                const SizedBox(width: 12),
                Expanded(child: Text(title)),
              ],
            ),
          ),
      ],
    );
  }

  Widget modelPicker() => Tooltip(
    message: pickerLabel,
    child: TextButton(
      key: const ValueKey('studio-model'),
      onPressed: c.busy || c.room?.head.unconfirmed == true
          ? null
          : chooseModel,
      style: TextButton.styleFrom(
        minimumSize: const Size(0, 40),
        padding: const EdgeInsets.symmetric(horizontal: 8),
        foregroundColor: colors.onSurface,
        backgroundColor: colors.surface,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            remote == null ? Icons.laptop_mac_outlined : Icons.dns_outlined,
            size: 16,
          ),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              pickerLabel,
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          const Icon(Icons.keyboard_arrow_down_rounded, size: 17),
        ],
      ),
    ),
  );

  Widget composer() => Padding(
    // Keep the text input connection when the draft status row appears.
    key: const ValueKey('studio-composer'),
    padding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
    child: DecoratedBox(
      decoration: BoxDecoration(
        border: Border.all(color: colors.outlineVariant),
        color: colors.surfaceContainerLow,
        borderRadius: BorderRadius.circular(18),
      ),
      child: Column(
        children: [
          if (!c.sending)
            TextField(
              key: const ValueKey('studio-input'),
              controller: draft,
              focusNode: editor,
              readOnly: _dispatching || (c.busy && !c.savingEditor),
              minLines: 2,
              maxLines: 5,
              decoration: InputDecoration(
                contentPadding: const EdgeInsets.fromLTRB(16, 14, 16, 4),
                border: InputBorder.none,
                hintText: linkedFolder == null ? '输入问题或描述任务…' : '描述你想在项目中完成的事…',
              ),
              onChanged: (text) => setState(() {
                _selectedIntent = null;
                _scheduleSave();
                if (text.isEmpty) {
                  editingModel = null;
                } else {
                  if (remote == null) editingModel ??= connection?.modelId;
                }
              }),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 0, 8, 6),
            child: Row(
              children: [
                if (!c.sending) ...[
                  extras(),
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: modelPicker(),
                    ),
                  ),
                  if (remote != null && linkedFolder != null)
                    Tooltip(
                      message: '预览需求后在本机查找源码',
                      child: TextButton(
                        key: const ValueKey('studio-locate'),
                        onPressed:
                            c.busy ||
                                _dispatching ||
                                !canSend ||
                                !validProjectInput(draft.text)
                            ? null
                            : () => locate(linkedFolder!),
                        style: TextButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 5),
                          minimumSize: const Size(40, 40),
                        ),
                        child: const Text('查源码'),
                      ),
                    ),
                  IconButton(
                    key: const ValueKey('studio-context'),
                    tooltip: '本轮上下文与输出上限',
                    icon: Icon(
                      choosing ? Icons.chat_outlined : Icons.tune_rounded,
                      size: 19,
                    ),
                    onPressed: c.busy
                        ? null
                        : () => setState(() => choosing = !choosing),
                  ),
                ] else
                  Expanded(
                    child: Text(
                      c.reconnectingDevice
                          ? '正在重连原设备…'
                          : c.waitingForGpu
                          ? '等待显卡释放…'
                          : c.deviceTurn
                          ? '设备正在回答…'
                          : '本机正在回答…',
                    ),
                  ),
                if (c.sending)
                  IconButton.filled(
                    tooltip: '停止回答',
                    onPressed: c.stopping ? null : c.stop,
                    icon: const Icon(Icons.stop_rounded),
                  )
                else
                  IconButton.filled(
                    key: const ValueKey('studio-send'),
                    tooltip: remote == null ? '发送' : '发送到 $deviceName',
                    onPressed:
                        c.busy ||
                            !canSend ||
                            c.project == null ||
                            draft.text.trim().isEmpty
                        ? null
                        : () => compose(true),
                    icon: const Icon(Icons.arrow_upward_rounded),
                  ),
              ],
            ),
          ),
        ],
      ),
    ),
  );
}
