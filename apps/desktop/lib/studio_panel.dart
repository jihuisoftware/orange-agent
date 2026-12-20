import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'chat_gateway.dart';
import 'chat_reference.dart';
import 'extensions_panel.dart';
import 'studio_sources.dart';
import 'owned_model.dart';
import 'src/rust/api/owned_node.dart';
import 'model_controller.dart';
import 'agent_controller.dart';
import 'studio_activity.dart';
import 'studio_lookup.dart';
import 'text_goal_session.dart';
import 'mission_driver.dart';
import 'personal_navigation.dart';
import 'project_progress.dart';
import 'src/rust/api/host.dart';
import 'src/rust/api/studio.dart';
import 'studio_controller.dart';
import 'studio_context.dart';
import 'studio_attachment.dart';
import 'vision_dialog.dart';
import 'studio_markdown.dart';

/// Persistent local chats are deliberately separate from device and tool sessions.
class StudioPanel extends StatefulWidget {
  const StudioPanel({
    super.key,
    required this.gateway,
    required this.workspaces,
    this.modelReady = true,
    this.localModel,
    this.memoryReference,
    this.knowledgeReference,
    this.modelInstance,
    this.coder = false,
    this.onTask,
    this.onProjectDesk,
    this.onProjectDraft,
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
  final String? modelInstance;
  final bool coder;
  final bool Function(WorkspaceView)? onTask;
  final ValueChanged<WorkspaceView>? onProjectDesk;
  final ValueChanged<ProjectDraft>? onProjectDraft;
  @override
  State<StudioPanel> createState() => StudioPanelState();
}

class StudioPanelState extends State<StudioPanel> {
  late final c = StudioController(widget.gateway);
  final search = TextEditingController(), draft = TextEditingController();
  final editor = FocusNode(), finder = FocusNode();
  final scroll = ScrollController();
  Timer? debounce;
  bool showList = false, activity = false;
  bool visitedBackups = false;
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
      !_unavailable &&
      !_wrongProfile &&
      (remote != null || (connection != null && !differentModel));
  String get modelLabel => widget.coder ? '代码 0.5B' : '通用 0.5B';

  OwnedDevice? remote;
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
    remote = saved?.device;
    _preferredLocal = saved?.localProfile ?? 'current';
    choices = TurnChoices();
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

  bool selectDevice(OwnedDevice? device) {
    if (!mounted || c.busy || c.hidden || c.room?.head.unconfirmed == true) {
      return false;
    }
    setState(() {
      remote = device;
      _preferredLocal = device == null ? _localProfile : 'current';
      resetChoices();
      _scheduleSave();
      showList = false;
      activity = false;
    });
    return true;
  }

  Future<List<OwnedDevice>> pairedModels() async {
    final devices = await listOwnedDevices(handle: c.handle);
    final groups = await Future.wait(
      devices.where((d) => d.state == 'ready').map((d) async {
        try {
          return await studioDeviceModels(handle: c.handle, peer: d.peer);
        } catch (_) {
          // Keep paired devices visible while offline, but never send via a fallback.
          return [
            OwnedDevice(
              device: d.device,
              peer: d.peer,
              endpoint: d.endpoint,
              backend: d.backend,
              modelSha256: d.modelSha256,
              state: 'unreachable',
            ),
          ];
        }
      }),
    );
    return groups.expand((group) => group).toList();
  }

  Future<void> projectTools() async {
    if (c.busy || c.hidden || c.project?.locked != false) return;
    if (dirty && !await _saveEditor()) return;
    if (!mounted || c.busy || c.hidden || c.project?.locked != false) return;
    _saveTimer?.cancel();
    final project = c.project!, handle = c.handle, generation = c.generation;
    final workspace = scopes
        .where((w) => w.workspaceId == project.workspaceId)
        .firstOrNull;
    final head = c.room?.head;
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
        final projects = await studioProjects(handle: handle);
        return current() && projects.contains(project);
      } catch (_) {
        return false;
      }
    }

    if (!await verify() || !mounted || !current()) return;
    final gateway = widget.gateway;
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
                subtitle: const Text('不自动填入会话或文件。工具参数须单独批准，引用仅在本机使用。'),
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
        protocol: choices.protocol,
        memory: widget.memoryReference,
        knowledge: widget.knowledgeReference,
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

  Future<void> chooseModel() async {
    if (c.busy) return;
    final devices = pairedModels();
    final target = await showDialog<Object>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: const Text('选择模型'),
        children: [
          SizedBox(
            width: 420,
            child: ListTile(
              key: const ValueKey('studio-local-model'),
              leading: const Icon(Icons.laptop_outlined),
              title: Text(
                widget.localModel == null && connection == null
                    ? '本机'
                    : '本机 · $modelLabel',
              ),
              subtitle: Text(
                connection != null
                    ? '已连接'
                    : widget.localModel == null
                    ? '本机服务未连接'
                    : '返回本机配置或启动模型',
              ),
              trailing: remote == null ? const Icon(Icons.check) : null,
              onTap: () => Navigator.pop(ctx, 'local'),
            ),
          ),
          if (widget.localModel != null)
            ListTile(
              leading: const Icon(Icons.tune),
              title: const Text('本机模型设置'),
              onTap: () => Navigator.pop(ctx, 'settings'),
            ),
          const Divider(),
          const Padding(
            padding: EdgeInsets.fromLTRB(24, 6, 20, 6),
            child: Text('自有设备 · 选择后直接发送'),
          ),
          FutureBuilder<List<OwnedDevice>>(
            future: devices,
            builder: (context, snapshot) {
              if (snapshot.hasError) {
                return const ListTile(title: Text('无法读取配对记录'));
              }
              if (!snapshot.hasData) return const LinearProgressIndicator();
              final ready = snapshot.data!;
              if (ready.isEmpty) return const ListTile(title: Text('还没有已配对设备'));
              return Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final d in ready)
                    ListTile(
                      key: ValueKey('studio-device-${d.peer}-${d.modelSha256}'),
                      enabled: d.state == 'ready',
                      leading: const Icon(Icons.dns_outlined),
                      title: Text(
                        d.state == 'ready'
                            ? ownedModelLabel(d.modelSha256)
                            : '设备暂时无法连接',
                      ),
                      subtitle: Text(
                        '${d.backend == "nvidia-llama.cpp" ? "NVIDIA GPU" : "CPU"} · ${d.endpoint}',
                      ),
                      trailing:
                          remote?.peer == d.peer &&
                              remote?.modelSha256 == d.modelSha256
                          ? const Icon(Icons.check)
                          : null,
                      onTap: d.state == 'ready'
                          ? () => Navigator.pop(ctx, d)
                          : null,
                    ),
                ],
              );
            },
          ),
          ListTile(
            title: const Text('管理自有设备'),
            leading: const Icon(Icons.devices),
            onTap: () => Navigator.pop(ctx, 'devices'),
          ),
        ],
      ),
    );
    if (!mounted || c.hidden || c.busy || target == null) return;
    if (target is OwnedDevice) {
      selectDevice(target);
    } else if (target == 'local') {
      selectDevice(null);
    } else {
      PersonalNavigation.jumpTo(
        context,
        target == 'devices' ? PersonalSection.devices : PersonalSection.models,
      );
    }
  }

  Future<void> inspectModel() async {
    final ticket = ++identityTicket;
    connection = null;
    inspecting = widget.modelReady;
    if (!inspecting) return;
    try {
      final actual = await widget.gateway.localModel();
      if (!mounted || ticket != identityTicket) return;
      if ((actual.displayName == 'orange-local-qwen-coder-v1') ==
          widget.coder) {
        connection = actual;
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
    choices = TurnChoices();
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
  List<WorkspaceView> get scopes => widget.workspaces
      .where(
        (w) => w.sessionAccess && w.permissionActive && w.sessionToken != null,
      )
      .toList();

  @override
  void initState() {
    super.initState();

    HardwareKeyboard.instance.addHandler(shortcuts);
    c.addListener(sync);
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
    } else if (!c.busy &&
        !c.hidden &&
        !identical(oldWidget.workspaces, widget.workspaces)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !c.hidden && !c.busy) unawaited(c.refresh());
      });
    }
  }

  void sync() {
    if (!mounted) return;
    final room = c.room;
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
      _restoreDefaults(room?.preferences);
      displayed = room?.head.id;
      count = room?.turns.length ?? 0;
      editingModel = null;
      draft.text = room?.draft ?? '';
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && scroll.hasClients) {
          scroll.jumpTo(scroll.position.maxScrollExtent);
        }
      });
    }
    setState(() {});
  }

  void hide() {
    _saveTimer?.cancel();
    debounce?.cancel();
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

    debounce?.cancel();
    _saveTimer?.cancel();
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

  Future<bool> leave() async {
    if (c.room?.head.unconfirmed == true || c.room?.head.archived == true) {
      return true;
    }
    if (await _saveEditor() && !dirty) return true;
    if (!mounted || c.hidden || c.busy) return false;
    return !dirty || await confirm('舍弃未保存的草稿？', '保存未完成，切换后会丢失当前编辑内容。', '舍弃草稿');
  }

  void cleanEditor() {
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
    if (lookup == null && !choices.plan(turns, before).valid) {
      setState(() => choosing = true);
      return;
    }
    final target = remote;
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
        await c.sendToDevice(
          target,
          before,
          options,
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
        '此项目的全部会话、草稿和备份密钥将永久删除。无法再恢复这些备份。不会改动目录文件。',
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
        '会话、草稿和备份密钥将永久删除。已创建的独立分支和恢复副本仍保留。',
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
        event is! KeyDownEvent ||
        PersonalNavigation.current(context) != PersonalSection.studio ||
        ModalRoute.of(context)?.isCurrent != true ||
        !(keyboard.isControlPressed || keyboard.isMetaPressed) ||
        keyboard.isAltPressed ||
        keyboard.isShiftPressed) {
      return false;
    }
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
                  h?.title ?? c.project?.title ?? '项目与会话',
                  style: Theme.of(context).textTheme.titleMedium,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (!compact)
                // The activity pane can leave less than 500 px for this
                // header, including all workspace and session actions.
                Expanded(
                  flex: 2,
                  child: Align(
                    alignment: AlignmentDirectional.centerEnd,
                    child: Tooltip(
                      message: pickerLabel,
                      child: TextButton.icon(
                        key: const ValueKey('studio-model'),
                        onPressed: c.busy || h?.unconfirmed == true
                            ? null
                            : chooseModel,
                        icon: Icon(
                          remote != null
                              ? Icons.dns_outlined
                              : Icons.memory_outlined,
                          size: 18,
                        ),
                        label: Text(
                          '$pickerLabel ▾',
                          maxLines: 1,
                          softWrap: false,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                  ),
                )
              else
                IconButton(
                  key: const ValueKey('studio-model'),
                  tooltip: pickerLabel,
                  onPressed: c.busy || h?.unconfirmed == true
                      ? null
                      : chooseModel,
                  icon: Icon(
                    remote != null ? Icons.dns_outlined : Icons.memory_outlined,
                  ),
                ),
              if (compact)
                IconButton(
                  tooltip: '新建会话',
                  icon: const Icon(Icons.add_comment_outlined),
                  onPressed: c.busy || locked ? null : create,
                ),
              IconButton(
                key: const ValueKey('studio-activity'),
                tooltip: '任务进度',
                onPressed: _toggleActivity,
                icon: Icon(
                  activity
                      ? Icons.view_sidebar_rounded
                      : Icons.view_sidebar_outlined,
                ),
              ),
              if (linked != null && !locked && widget.onProjectDesk != null)
                IconButton(
                  key: const ValueKey('studio-project-desk'),
                  tooltip: '在关联目录测试与编程',
                  icon: const Icon(Icons.code),
                  onPressed: c.busy
                      ? null
                      : () => widget.onProjectDesk!(linked),
                ),
              if (linked != null && !locked && widget.onTask != null)
                IconButton(
                  tooltip: '在关联目录开始工作区任务 · ${linked.displayPath}',
                  icon: const Icon(Icons.folder_open_outlined),
                  onPressed: c.busy
                      ? null
                      : () {
                          if (!widget.onTask!(linked)) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                content: Text('请先处理任务页中的草稿或正在运行的任务。'),
                              ),
                            );
                          }
                        },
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
                                      : c.preview.isEmpty
                                      ? (c.deviceTurn
                                            ? '正在等待设备回答…'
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
        if (c.room?.pendingPeer != null && !c.sending && !locked)
          FilledButton.tonalIcon(
            onPressed: c.busy ? null : c.resumeDevice,
            icon: const Icon(Icons.sync),
            label: const Text('查询原设备回答'),
          ),
        if (h?.unconfirmed == true && !c.sending)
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
          if ((_unavailable || _wrongProfile) && !c.sending)
            TextButton.icon(
              icon: const Icon(Icons.link_off),
              onPressed: c.busy ? null : chooseModel,
              label: Text(
                _unavailable ? '原设备已断开，请重新选择模型' : '此会话使用其他本机模型，请切回原模型',
              ),
            )
          else if (remote != null && !c.sending)
            Text(
              '发送到 $deviceName · ${remote!.endpoint} · ${choices.plan(turns, draft.text).selection.ordinals.isEmpty ? "仅本条" : "含已选历史"}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodySmall,
            )
          else if (connection == null &&
              !c.sending &&
              widget.localModel != null)
            modelPrompt(widget.localModel!),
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

  Widget welcome() => Center(
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(18),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            padding: const EdgeInsets.all(15),
            decoration: BoxDecoration(
              color: colors.primaryContainer,
              borderRadius: BorderRadius.circular(22),
            ),
            child: Icon(
              Icons.auto_awesome_rounded,
              size: 30,
              color: colors.primary,
            ),
          ),
          const SizedBox(height: 14),
          Text(
            '今天想一起做什么？',
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.headlineSmall
                ?.copyWith(fontWeight: FontWeight.w600, letterSpacing: -.5),
          ),
          const SizedBox(height: 8),
          Text(
            '对话保存在本机。不会自动读取项目文件。',
            textAlign: TextAlign.center,
            style: TextStyle(color: colors.onSurfaceVariant),
          ),
          const SizedBox(height: 16),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            alignment: WrapAlignment.center,
            children: [
              for (final (name, section, icon) in [
                ('规划目标', PersonalSection.goal, Icons.flag_outlined),
                ('工作区任务', PersonalSection.task, Icons.folder_open_outlined),
                ('临时对话', PersonalSection.chat, Icons.forum_outlined),
              ])
                ActionChip(
                  avatar: Icon(icon, size: 17),
                  label: Text(name),
                  onPressed: c.busy
                      ? null
                      : () => PersonalNavigation.jumpTo(context, section),
                ),
            ],
          ),
        ],
      ),
    ),
  );

  Widget composer() => Padding(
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
              minLines: 1,
              maxLines: 4,
              decoration: const InputDecoration(
                contentPadding: EdgeInsets.fromLTRB(16, 12, 16, 4),
                border: InputBorder.none,
                hintText: '输入问题，⌘/Ctrl + Enter 发送',
              ),
              onChanged: (text) => setState(() {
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
                if (!c.sending)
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
                if (!c.sending && remote != null && c.project?.locked == false)
                  if (scopes
                          .where((w) => w.workspaceId == c.project?.workspaceId)
                          .firstOrNull
                      case final folder?)
                    IconButton(
                      key: const ValueKey('studio-locate'),
                      tooltip: '设备规划 · 本机查找源码（单行需求，最多 800 字节）',
                      onPressed:
                          c.busy ||
                              _dispatching ||
                              !canSend ||
                              !validProjectInput(draft.text)
                          ? null
                          : () => locate(folder),
                      icon: const Icon(Icons.manage_search, size: 20),
                    ),
                if (!c.sending && remote == null)
                  IconButton(
                    key: const ValueKey('studio-vision'),
                    tooltip: '本机图片问答与文字提取',
                    icon: const Icon(Icons.image_outlined, size: 19),
                    onPressed: c.busy
                        ? null
                        : () => showDialog<void>(
                            context: context,
                            barrierDismissible: false,
                            builder: (_) =>
                                VisionDialog(handle: widget.gateway.handle),
                          ),
                  ),
                if (!c.sending &&
                    remote == null &&
                    !widget.coder &&
                    c.project?.workspaceId != null)
                  IconButton(
                    key: const ValueKey('studio-attach'),
                    tooltip: '引用项目文件',
                    icon: const Icon(Icons.attach_file_rounded, size: 19),
                    onPressed: c.busy
                        ? null
                        : () {
                            final workspace = scopes
                                .where(
                                  (w) =>
                                      w.workspaceId == c.project?.workspaceId,
                                )
                                .firstOrNull;
                            if (workspace == null) return;
                            showDialog<void>(
                              context: context,
                              barrierDismissible: false,
                              builder: (context) => StudioAttachmentDialog(
                                gateway: widget.gateway,
                                projectId: c.projectId,
                                scope: HostWorkspaceRef(
                                  workspaceId: workspace.workspaceId,
                                  permissionVersion:
                                      workspace.permissionVersion,
                                  sessionToken: workspace.sessionToken!,
                                ),
                              ),
                            );
                          },
                  ),
                if (!c.sending)
                  IconButton(
                    tooltip: '保存草稿',
                    key: const ValueKey('studio-save'),
                    onPressed:
                        !dirty ||
                            c.busy ||
                            (differentModel && c.room?.modelId == null)
                        ? null
                        : () => compose(false),
                    icon: const Icon(Icons.save_outlined, size: 19),
                  ),
                Expanded(
                  child: Text(
                    c.sending
                        ? (c.deviceTurn ? '设备正在回答…' : '本机正在回答…')
                        : c.savingEditor
                        ? '正在保存到本机…'
                        : dirty
                        ? '引用 ${choices.plan(turns, draft.text).selection.ordinals.length} 轮 · 未保存'
                        : draft.text.isNotEmpty
                        ? '草稿已保存在本机'
                        : turns.isNotEmpty
                        ? '引用 ${choices.plan(turns, draft.text).selection.ordinals.length} 轮 · 本机会话'
                        : '会话保存在本机',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodySmall,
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
