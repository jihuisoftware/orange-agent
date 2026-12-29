import 'dart:async';
import 'dart:io';

import 'linux_node_panel.dart';

import 'package:flutter/material.dart';

import 'agent_controller.dart';
import 'chat_panel.dart';
import 'studio_panel.dart';
import 'text_goal_panel.dart';
import 'text_goal_session.dart';
import 'mission_driver.dart';
import 'goal_journal.dart';
import 'workspace_checks_panel.dart';
import 'project_report_panel.dart';
import 'chat_gateway.dart';
import 'agent_panel.dart';
import 'creation_panel.dart';
import 'editing_panel.dart';
import 'first_run_guide.dart';
import 'model_controller.dart';
import 'desktop_background.dart';
import 'model_panel.dart';
import 'owned_node_panel.dart';
import 'extensions_panel.dart';
import 'resources_panel.dart';
import 'personal_media_panel.dart' show LocalMediaPanel;
import 'personal_account_panel.dart';
import 'personal_account_area.dart';
import 'personal_diagnostics.dart';
import 'personal_update_panel.dart';
import 'worker_drain.dart';
import 'personal_navigation.dart';
import 'project_progress.dart';
import 'memory_controller.dart';
import 'knowledge_panel.dart';
import 'memory_panel.dart';
import 'recovery_controller.dart';
import 'recovery_panel.dart';
import 'retention_controller.dart';
import 'retention_panel.dart';
import 'src/rust/api/host.dart';
import 'workspaces.dart';

/// Scope-owning workspace widget remains mounted alongside conversation views.
/// Navigating history does not dispose its native directory selections.
class LocalAgentShell extends StatefulWidget {
  const LocalAgentShell({
    super.key,
    required this.host,
    required this.serviceDirectory,
    this.manageService = true,
    this.studioHeight = 560,
    this.guidePreference,
  });
  final HostView host;
  final Future<String> Function() serviceDirectory;
  final bool manageService;
  final double studioHeight;
  final GuidePreference? guidePreference;
  @override
  State<LocalAgentShell> createState() => _LocalAgentShellState();
}

class _LocalAgentShellState extends State<LocalAgentShell>
    with WidgetsBindingObserver {
  late final AgentController controller;
  late final RecoveryController recovery;
  late final RetentionController retention;
  late final MemoryController memory;
  ModelController? models;
  DesktopBackground? background;
  final diagnostics = PersonalDiagnostics();

  late final MissionDriver missions;
  late final TextGoalSession goalSession;
  bool _wasReady = false;
  void recordModelState() {
    diagnostics.observe(models?.view);
    final ready = models?.view?.phase == 'ready';
    if (ready && !_wasReady) unawaited(missions.refresh(retry: true));
    _wasReady = ready;
  }

  final directories = GlobalKey<WorkspacePanelState>();
  final taskPanel = GlobalKey<AgentPanelState>();
  final memoryPanel = GlobalKey<MemoryPanelState>();
  final deviceEntry = GlobalKey();
  final workbench = GlobalKey<StudioPanelState>();
  final mediaEntry = GlobalKey();
  final accountPanel = GlobalKey<PersonalAccountAreaState>();
  final knowledgePanel = GlobalKey<KnowledgePanelState>();
  List<WorkspaceView> workspaces = [];
  WorkspaceView? deskWorkspace;
  ProjectDraft? pendingProjectDraft;

  ProjectDraft? takeProjectDraft() {
    final next = pendingProjectDraft;
    pendingProjectDraft = null;
    return next;
  }

  List<CreationAccessView> creations = [];
  List<EditingAccessView> editings = [];
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    goalSession = TextGoalSession(widget.host.handle);
    missions = MissionDriver(widget.host.handle)..start();
    if (widget.manageService) {
      models = ModelController(
        widget.host.handle,
        beforeStop: () {
          controller.clearModel();
        },
      );
    }
    controller = AgentController(
      models == null
          ? NativeAgentCommands(widget.host.handle)
          : ManagedAgentCommands(widget.host.handle, models!),
      serviceDirectory: models == null
          ? widget.serviceDirectory
          : () async => 'managed',
    );
    recovery = RecoveryController(NativeRecoveryCommands(widget.host.handle));
    retention = RetentionController(
      NativeRetentionCommands(widget.host.handle),
    );
    memory = MemoryController(NativeMemoryCommands(widget.host.handle));
    memory.addListener(memoryChanged);
    memory.refresh();
    models?.addListener(recordModelState);
    models?.configure();
    if (Platform.isMacOS && widget.manageService) {
      background = DesktopBackground(
        widget.host.handle,
        models,
        () async => await workbench.currentState?.checkpointForQuit() ?? true,
      )..start();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) pendingProjectDraft = null;
  }

  @override
  void dispose() {
    background?.dispose();
    WidgetsBinding.instance.removeObserver(this);
    pendingProjectDraft = null;
    goalSession.dispose();
    missions.dispose();
    models?.removeListener(recordModelState);
    models?.dispose();
    controller.dispose();
    recovery.dispose();
    retention.dispose();
    memory.removeListener(memoryChanged);
    memory.dispose();
    super.dispose();
  }

  String? memoryIdentity;
  void memoryChanged() {
    final selection = memory.selection;
    final identity = selection == null
        ? null
        : [
            selection.sessionToken,
            ...selection.sources.memoryTokens,
            ...selection.sources.workspaceIds,
          ].join('|');
    if (identity == memoryIdentity || !mounted) return;
    memoryIdentity = identity;
    if (controller.usesMemory) controller.hideContent();
    setState(() {});
  }

  void changed(List<WorkspaceView> rows) {
    if (!mounted) return;
    for (final old in workspaces) {
      final current = rows.where((w) => w.workspaceId == old.workspaceId);
      if (current.isEmpty ||
          current.single.permissionVersion != old.permissionVersion ||
          (old.sessionAccess && !current.single.sessionAccess)) {
        recovery.workspaceStopping(old.workspaceId);
        retention.workspaceStopping(old.workspaceId);
        memory.workspaceStopping(old.workspaceId);
      }
    }
    final accessChanged =
        rows.length != workspaces.length || !rows.every(workspaces.contains);
    setState(() {
      workspaces = rows;
      if (!rows.contains(deskWorkspace)) {
        deskWorkspace = null;
        pendingProjectDraft = null;
      }
    });
    if (controller.workspaceId != null &&
        !rows.any(
          (w) =>
              w.workspaceId == controller.workspaceId &&
              w.sessionAccess &&
              w.permissionActive,
        )) {
      controller.hideContent(stoppingWorkspace: controller.workspaceId);
    }
    if (accessChanged) unawaited(models?.retryAfterWorkspaceChange());
  }

  void _select(GuideTarget target) {
    if (!mounted) return;
    if (const {
      GuideTarget.orders,
      GuideTarget.jobs,
      GuideTarget.checkout,
      GuideTarget.activity,
      GuideTarget.wallet,
      GuideTarget.budgets,
      GuideTarget.supply,
      GuideTarget.earnings,
    }.contains(target)) {
      PersonalNavigation.jumpTo(context, PersonalSection.account);
    }
    switch (target) {
      case GuideTarget.models:
        PersonalNavigation.jumpTo(context, PersonalSection.models);
      case GuideTarget.studio:
        PersonalNavigation.jumpTo(context, PersonalSection.studio);
      case GuideTarget.workspace:
        PersonalNavigation.jumpTo(context, PersonalSection.workspace);
      case GuideTarget.task:
        PersonalNavigation.jumpTo(context, PersonalSection.task);
      case GuideTarget.knowledge:
        PersonalNavigation.jumpTo(context, PersonalSection.knowledge);
      case GuideTarget.media:
      case GuideTarget.devices:
        PersonalNavigation.jumpTo(
          context,
          target == GuideTarget.media
              ? PersonalSection.media
              : PersonalSection.devices,
        );
        final entry = target == GuideTarget.media ? mediaEntry : deviceEntry;
        final where = entry.currentContext;
        if (where != null) {
          Scrollable.ensureVisible(where, alignment: 0.12);
        }
      case GuideTarget.orders:
        accountPanel.currentState?.showOrder();
      case GuideTarget.jobs:
        accountPanel.currentState?.showRecovery();
      case GuideTarget.checkout:
        accountPanel.currentState?.showCheckout();
      case GuideTarget.activity:
        accountPanel.currentState?.showActivity();
      case GuideTarget.wallet:
        accountPanel.currentState?.openScope(PersonalReadScope.wallet);
      case GuideTarget.budgets:
        accountPanel.currentState?.openScope(PersonalReadScope.budgets);
      case GuideTarget.supply:
        accountPanel.currentState?.showSupply();
      case GuideTarget.earnings:
        accountPanel.currentState?.openScope(PersonalReadScope.earnings);
    }
  }

  LocalModelState get _modelState {
    final model = models;
    if (model == null) return LocalModelState.external;
    if (model.starting || model.stopping) return LocalModelState.checking;
    if (model.error != null ||
        model.view?.failure != null ||
        model.startUnconfirmed) {
      return LocalModelState.unavailable;
    }
    final view = model.view;
    if (view == null || model.busy) return LocalModelState.checking;
    if (!view.installed) return LocalModelState.missing;
    return switch (view.phase) {
      'ready' =>
        model.readyForStudio
            ? LocalModelState.ready
            : LocalModelState.unavailable,
      'idle' || 'stopped' => LocalModelState.installed,
      'starting' || 'stopping' => LocalModelState.checking,
      _ => LocalModelState.unavailable,
    };
  }

  bool stageReference(String text) {
    if (!mounted || taskPanel.currentState?.stageReviewedText(text) != true) {
      return false;
    }
    PersonalNavigation.jumpTo(context, PersonalSection.task);
    return true;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (PersonalNavigation.current(context) != PersonalSection.studio) {
      deskWorkspace = null;
      pendingProjectDraft = null;
    }
  }

  void openDesk(WorkspaceView w, [ProjectDraft? request]) {
    if (!mounted ||
        !workspaces.contains(w) ||
        !w.sessionAccess ||
        !w.permissionActive ||
        w.sessionToken == null ||
        PersonalNavigation.current(context) != PersonalSection.studio) {
      return;
    }
    pendingProjectDraft = request;
    setState(() => deskWorkspace = w);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (identical(pendingProjectDraft, request)) pendingProjectDraft = null;
    });
  }

  bool _stagePersonalDraft(String question, String answer) {
    if (memoryPanel.currentState?.stagePersonalDraft(question, answer) !=
        true) {
      return false;
    }
    PersonalNavigation.jumpTo(context, PersonalSection.memory);
    return true;
  }

  Widget _studio() {
    Widget home() => StudioPanel(
      chooseFolder: Platform.isMacOS
          ? () async {
              final panel = directories.currentState;
              if (panel == null || panel.busy) {
                return (folder: null, error: '正在更新目录，请稍后再试。');
              }
              final folder = await panel.choose();
              return (folder: folder, error: panel.error);
            }
          : null,
      projectDesk: deskWorkspace == null || !workspaces.contains(deskWorkspace)
          ? null
          : ProjectDeskPanel(
              key: ValueKey(('inline-desk', deskWorkspace!.workspaceId)),
              handle: widget.host.handle,
              workspace: deskWorkspace!,
              takeDraft: takeProjectDraft,
              savedInput: (request) =>
                  workbench.currentState?.savedProjectInput(request),
              editings: editings,
              creations: creations,
              onExit: () => setState(() {
                deskWorkspace = null;
                pendingProjectDraft = null;
              }),
            ),
      memoryReference: memory.chatReference,
      stageLesson: _stagePersonalDraft,
      memoryWriteAccess: () =>
          memory.scope?.shared == false &&
              memory.scope?.enabled == true &&
              memory.canWrite &&
              !memory.busy &&
              memory.preview == null &&
              memory.pendingRequest == null
          ? memory.selection
          : null,
      onFactChanged: () {
        if (!memory.busy &&
            memory.entry == null &&
            memory.preview == null &&
            memory.pendingRequest == null) {
          unawaited(memory.loadEntries());
        }
      },
      memoryAccess: () =>
          memory.scope?.shared == false ? memory.selection : null,
      knowledgeReference: () => knowledgePanel.currentState?.chatReference(),
      knowledgeAccess: () => knowledgePanel.currentState?.activeCollection(),
      toWorkspaceDraft: stageReference,
      goalSession: goalSession,
      missions: missions,
      agent: controller,
      key: workbench,
      gateway: ChatGateway(widget.host.handle),
      workspaces: workspaces,
      onProjectDraft: (request) {
        if (!mounted ||
            request.handle != widget.host.handle ||
            !workspaces.contains(request.workspace)) {
          return;
        }
        openDesk(request.workspace, request);
      },
      onProjectDesk: openDesk,
      onSharedTask: (source) {
        PersonalNavigation.jumpTo(context, PersonalSection.account);
        accountPanel.currentState?.showSharedOrder(source);
      },
      onTask: (w) {
        if (taskPanel.currentState?.selectProjectFolder(w) != true) {
          return false;
        }
        PersonalNavigation.jumpTo(context, PersonalSection.task);
        return true;
      },
      modelReady: models == null || _modelState == LocalModelState.ready,
      localModel: models,
      modelInstance: models?.view?.instanceId,
      coder: models?.coder ?? false,
    );
    final service = models;
    return service == null
        ? home()
        : ListenableBuilder(listenable: service, builder: (_, _) => home());
  }

  Widget _guide(GlobalKey<FirstRunGuideState> key) {
    Widget guide() => FirstRunGuide(
      openInitially: false,
      key: key,
      preference: widget.guidePreference,
      model: _modelState,
      hasWorkspace: workspaces.any(
        (row) => row.permissionActive && row.sessionAccess,
      ),
      onSelect: _select,
    );
    final model = models;
    if (model == null) return guide();
    return ListenableBuilder(listenable: model, builder: (_, _) => guide());
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      if (PersonalNavigation.guideOf(context) case final key?) _guide(key),
      WorkbenchPage(
        PersonalSection.studio,
        child: SectionTarget(
          PersonalSection.studio,
          child: SizedBox(
            height: widget.studioHeight.clamp(400, 1600),
            child: _studio(),
          ),
        ),
      ),
      const TaskDestination(),
      WorkbenchPage(
        PersonalSection.projects,
        child: SectionTarget(
          PersonalSection.projects,
          child: ProjectReportPanel(
            key: ValueKey(widget.host.handle),
            editings: editings,
            creations: creations,
            gateway: ChatGateway(widget.host.handle),
            workspaces: workspaces,
          ),
        ),
      ),
      WorkbenchPage(
        PersonalSection.checks,
        child: SectionTarget(
          PersonalSection.checks,
          child: WorkspaceChecksPanel(
            key: ValueKey(widget.host.handle),
            gateway: ChatGateway(widget.host.handle),
            workspaces: workspaces,
            edits: editings,
          ),
        ),
      ),
      WorkbenchPage(
        PersonalSection.goal,
        child: SectionTarget(
          PersonalSection.goal,
          child: TextGoalPanel(
            session: goalSession,
            revealOrigin: (origin) async =>
                await workbench.currentState?.revealOrigin(origin) ?? false,
            missions: missions,
            toWorkspaceDraft: stageReference,
            journal: GoalJournal(widget.host.handle),
            key: ValueKey(widget.host.handle),
            gateway: ChatGateway(widget.host.handle),
          ),
        ),
      ),
      WorkbenchPage(
        PersonalSection.chat,
        child: SectionTarget(
          PersonalSection.chat,
          child: ChatPanel(
            key: ValueKey(widget.host.handle),
            onSharedTask: (source, codex) {
              PersonalNavigation.jumpTo(context, PersonalSection.account);
              accountPanel.currentState?.showSharedOrder(source, codex: codex);
            },
            gateway: ChatGateway(widget.host.handle),
            memory: memory.chatReference,
            toMemory: _stagePersonalDraft,
            knowledge: () => knowledgePanel.currentState?.chatReference(),
          ),
        ),
      ),
      if (models != null)
        WorkbenchPage(
          PersonalSection.models,
          child: SectionTarget(
            PersonalSection.models,
            child: ModelPanel(
              controller: models!,
              onStudio: () =>
                  PersonalNavigation.jumpTo(context, PersonalSection.studio),
            ),
          ),
        ),
      WorkbenchPage(
        PersonalSection.media,
        child: SectionTarget(
          PersonalSection.media,
          child: KeyedSubtree(key: mediaEntry, child: const LocalMediaPanel()),
        ),
      ),
      WorkbenchPage(
        PersonalSection.resources,
        child: SectionTarget(
          PersonalSection.resources,
          child: ResourcesPanel(
            key: ValueKey(widget.host.handle),
            handle: widget.host.handle,
            onModels: models == null
                ? null
                : () => PersonalNavigation.jumpTo(
                    context,
                    PersonalSection.models,
                  ),
          ),
        ),
      ),
      WorkbenchPage(
        PersonalSection.extensions,
        child: SectionTarget(
          PersonalSection.extensions,
          child: ExtensionsPanel(
            key: ValueKey(widget.host.handle),
            gateway: ChatGateway(widget.host.handle),
            otherIdentity: () => accountPanel.currentState?.visibleIdentity,
            orderInUse: () => accountPanel.currentState?.orderInUse ?? false,
          ),
        ),
      ),
      WorkbenchPage(
        PersonalSection.devices,
        child: SectionTarget(
          PersonalSection.devices,
          child: KeyedSubtree(
            key: deviceEntry,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (Platform.isLinux) const LinuxNodePanel(),
                OwnedNodePanel(
                  onChat: (d) {
                    if (workbench.currentState?.selectDevice(d) == true) {
                      PersonalNavigation.jumpTo(
                        context,
                        PersonalSection.studio,
                      );
                    } else {
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('请先在工作台处理当前任务。')),
                      );
                    }
                  },
                  toWorkspaceDraft: stageReference,
                  workspaces: workspaces,
                  key: ValueKey(widget.host.handle),
                  handle: widget.host.handle,
                ),
              ],
            ),
          ),
        ),
      ),
      WorkbenchPage(
        PersonalSection.account,
        child: SectionTarget(
          PersonalSection.account,
          child: PersonalAccountArea(
            key: accountPanel,
            workbenchDraft: () => workbench.currentState?.shareableDraft(),
            workbenchExcerpt: () => workbench.currentState?.shareableExcerpt(),
            handle: widget.host.handle,
          ),
        ),
      ),
      WorkbenchPage(
        PersonalSection.workspace,
        child: SectionTarget(
          PersonalSection.workspace,
          child: WorkspacePanel(
            key: directories,
            host: widget.host,
            onChanged: changed,
            onAccessStopping: (id) {
              knowledgePanel.currentState?.workspaceStopping(id);
              controller.hideContent(stoppingWorkspace: id);
              recovery.workspaceStopping(id);
              retention.workspaceStopping(id);
              memory.workspaceStopping(id);
            },
            onOpenRun: (run) {
              PersonalNavigation.jumpTo(
                context,
                run.phase == 'recovery_required'
                    ? PersonalSection.recovery
                    : PersonalSection.task,
              );
              if (run.phase == 'recovery_required') {
                controller.hideContent();
                recovery.selectRun(run);
                controller.load(
                  run.runId,
                  reopen: true,
                  expectedWorkspace: run.workspaceId,
                  observedSummary: run,
                );
              } else {
                controller.load(
                  run.runId,
                  reopen: true,
                  expectedWorkspace: run.workspaceId,
                  observedSummary: run,
                );
              }
            },
          ),
        ),
      ),
      WorkbenchPage(
        PersonalSection.knowledge,
        child: SectionTarget(
          PersonalSection.knowledge,
          child: KnowledgePanel(
            key: knowledgePanel,
            handle: widget.host.handle,
            workspaces: workspaces,
          ),
        ),
      ),
      WorkbenchPage(
        PersonalSection.workspace,
        child: CreationPanel(
          host: widget.host,
          workspaces: workspaces,
          onChanged: (rows) {
            if (mounted) setState(() => creations = rows);
          },
          onStopping: controller.creationStopping,
        ),
      ),
      WorkbenchPage(
        PersonalSection.workspace,
        child: EditingPanel(
          host: widget.host,
          workspaces: workspaces,
          onChanged: (rows) {
            if (mounted) setState(() => editings = rows);
          },
          onStopping: controller.editingStopping,
        ),
      ),
      WorkbenchPage(
        PersonalSection.recovery,
        child: SectionTarget(
          PersonalSection.recovery,
          child: RecoveryPanel(
            controller: recovery,
            supported: widget.host.availableEditTools.contains('apply_patch'),
          ),
        ),
      ),
      WorkbenchPage(
        PersonalSection.retention,
        child: SectionTarget(
          PersonalSection.retention,
          child: RetentionPanel(
            controller: retention,
            supported: widget.host.availableEditTools.contains('apply_patch'),
          ),
        ),
      ),
      WorkbenchPage(
        PersonalSection.memory,
        child: SectionTarget(
          PersonalSection.memory,
          child: MemoryPanel(
            key: memoryPanel,
            controller: memory,
            workspaces: workspaces,
          ),
        ),
      ),
      WorkbenchPage(
        PersonalSection.task,
        child: AgentPanel(
          key: taskPanel,
          memory: memory.selection,
          memoryWrite: memory.canWrite,
          controller: controller,
          workspaces: workspaces,
          creations: creations,
          editings: editings,
        ),
      ),
      WorkbenchPage(
        PersonalSection.updates,
        child: SectionTarget(
          PersonalSection.updates,
          child: PersonalUpdatePanel(
            host: widget.host,
            drain: () =>
                accountPanel.currentState?.drain ?? WorkerDrain.unverified,
            showSupply: () {
              PersonalNavigation.jumpTo(context, PersonalSection.account);
              accountPanel.currentState?.showSupply();
            },
          ),
        ),
      ),
      WorkbenchPage(
        PersonalSection.diagnostics,
        child: SectionTarget(
          PersonalSection.diagnostics,
          child: DiagnosticPreviewButton(
            host: widget.host,
            diagnostics: diagnostics,
          ),
        ),
      ),
    ],
  );
}
