part of 'studio_panel.dart';

/// Bind the preview to an editor revision and resolve only the chosen route.
/// Revalidate before the handoff, including when the user changes task kind.
extension _StudioTaskDispatch on StudioPanelState {
  bool get _canPlan => !c.busy && _canRequestTask;

  bool get _canRequestTask =>
      widget.goalSession?.matches(c.handle) == true &&
      c.project?.locked == false &&
      c.room?.head.unconfirmed != true &&
      c.room?.head.archived != true &&
      activeJob == null &&
      !c.hidden &&
      !_dispatching &&
      (!c.busy || (c.savingEditor && _savingDraft != null)) &&
      !_pickingFolder &&
      !_composing;

  // Availability changes may block an action. They must never turn it
  // into a chat request to a device behind the user's back.
  TaskEntry? get _taskEntry {
    if (widget.goalSession == null ||
        draft.text.trim().isEmpty ||
        _composing ||
        ModelNeed.marked(draft.text)) {
      return null;
    }
    final entry = TaskEntry.suggest(draft.text, selected: _selectedIntent);
    if (entry == null || modelNeed(draft.text).localOnly) return null;
    return entry;
  }

  // Only wait for this editor's in-flight checkpoint. Do not queue an
  // action across a revision, destination, project, or input change.
  Future<bool> _finishEditorWrite(String shown) async {
    final saving = _savingDraft;
    if (!mounted ||
        !c.savingEditor ||
        saving == null ||
        _dispatching ||
        _composing ||
        shown != draft.text) {
      return false;
    }
    final generation = c.generation,
        origin = c.projectId,
        room = c.room?.head.id;
    final session = widget.goalSession,
        model = connection?.modelId,
        peer = remote;
    final selected = choices;
    _updateTask(() => _dispatching = true);
    try {
      return await saving &&
          mounted &&
          c.live(generation) &&
          !c.busy &&
          !_composing &&
          shown == draft.text &&
          c.projectId == origin &&
          session == widget.goalSession &&
          model == connection?.modelId &&
          peer == remote &&
          identical(selected, choices) &&
          (room == null || c.room?.head.id == room);
    } finally {
      if (mounted) _updateTask(() => _dispatching = false);
    }
  }

  Future<void> _submitDraft(String shown, TaskEntry? entry) async {
    if (!mounted || shown != draft.text || _dispatching || _composing) return;
    if (entry != _taskEntry || (entry != null && !_canRequestTask)) return;
    if (c.savingEditor && !await _finishEditorWrite(shown)) return;
    if (!mounted ||
        _dispatching ||
        _composing ||
        c.busy ||
        c.hidden ||
        shown != draft.text ||
        entry != _taskEntry ||
        (entry != null &&
            PersonalNavigation.current(context) != PersonalSection.studio) ||
        ModalRoute.of(context)?.isCurrent != true) {
      return;
    }
    if (entry == null) {
      await compose(true);
    } else {
      await previewTask(entry: entry);
    }
  }

  Future<void> previewTask({TaskEntry? entry}) async {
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
    _updateTask(() => _dispatching = true);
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
      var checkedMissions = true;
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
          checkedMissions = false;
          notify('暂时无法核对协作分工，其余任务入口仍可使用。');
        }
      }
      if (!mounted ||
          !current() ||
          PersonalNavigation.current(context) != PersonalSection.studio) {
        return;
      }
      TaskAvailability availability() => TaskAvailability(
        canRecall: widget.memoryAccess?.call() != null,
        canRecord: widget.memoryWriteAccess?.call() != null,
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
      );
      final shown = availability();
      final localAction = switch (entry) {
        TaskEntry.records => AssistantCommand.records,
        TaskEntry.reviewSales => AssistantCommand.reviewSales,
        TaskEntry.workspaceSearch when folder != null =>
          AssistantCommand.workspaceSearch,
        TaskEntry.plugin => AssistantCommand.plugin,
        TaskEntry.terminal => AssistantCommand.terminal,
        TaskEntry.browser => AssistantCommand.browser,
        TaskEntry.search => AssistantCommand.search,
        _ => null,
      };
      if (checkedMissions &&
          (localAction != null || entry == TaskEntry.assistant) &&
          !shown.linked &&
          !shown.missionLinked &&
          !shown.serviceLinked &&
          utf8.encode(text).length <= 1800) {
        _updateTask(() => _dispatching = false);
        await projectAssistant(
          command: localAction,
          planOnOpen: entry == TaskEntry.assistant,
        );
        return;
      }
      final accessAtPreview = widget.memoryAccess?.call();
      bool recallCurrent() =>
          accessAtPreview != null &&
          current() &&
          sameMemoryAccess(widget.memoryAccess?.call(), accessAtPreview);
      final intent = _selectedIntent ?? TaskIntent.infer(text);
      TaskSelection? choice = checkedMissions
          ? entry?.resolve(TaskPlan(text, intent, shown))
          : null;
      if (choice == null) {
        final route = DialogRoute<TaskSelection>(
          context: context,
          builder: (_) => TaskPreview(
            text: text,
            selected: _selectedIntent,
            onIntentChanged: (next) {
              if (current()) _updateTask(() => _selectedIntent = next);
            },
            loadTools: () =>
                FlowInventory.read(handle, toolScope(project, head)),
            available: shown,
            loadRecall: shown.canRecall
                ? () => recallHint(
                    handle,
                    project,
                    text,
                    () => widget.memoryAccess?.call(),
                    recallCurrent,
                  )
                : null,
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

        final lifecycle = AppLifecycleListener(
          onInactive: close,
          onHide: close,
        );
        c.addListener(onChange);
        final watchMemory = accessAtPreview == null
            ? null
            : Timer.periodic(const Duration(seconds: 1), (_) {
                if (!closed && !recallCurrent()) close();
              });
        try {
          choice = await Navigator.of(context).push(route);
        } finally {
          watchMemory?.cancel();
          c.removeListener(onChange);
          lifecycle.dispose();
        }
        if (closed ||
            !mounted ||
            !current() ||
            PersonalNavigation.current(context) != PersonalSection.studio) {
          return;
        }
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
      if (const {
            TaskDestinationChoice.recall,
            TaskDestinationChoice.remember,
          }.contains(selection.destination) &&
          !recallCurrent()) {
        notify('记忆授权已变更，请重新打开。');
        return;
      }
      final livePlan = TaskPlan(text, selection.intent, availability());
      if (!livePlan.permits(selection.destination)) {
        notify('可用工具或目标已变化，请重新预览。没有发起调用。');
        return;
      }
      final command = switch ((entry, selection.destination)) {
        (TaskEntry.sales, TaskDestinationChoice.sales) =>
          AssistantCommand.sales,
        (TaskEntry.project, TaskDestinationChoice.project) =>
          AssistantCommand.project,
        (TaskEntry.reader, TaskDestinationChoice.reader) =>
          AssistantCommand.reader,
        _ => null,
      };
      if (command != null && utf8.encode(text).length <= 1800) {
        _updateTask(() => _dispatching = false);
        await projectAssistant(command: command);
        return;
      }
      switch (selection.destination) {
        case TaskDestinationChoice.remember:
          final access = widget.memoryWriteAccess;
          final permission = access?.call();
          if (access == null || permission == null || !current()) return;
          final changed = await showDialog<bool>(
            context: context,
            barrierDismissible: false,
            builder: (_) => MemoryFactDialog(
              facts: livePlan.suggestions,
              handle: handle,
              scope: toolScope(project, head),
              selection: permission,
              access: access,
              current: current,
            ),
          );
          if (changed == true && mounted && c.handle == handle) {
            widget.onFactChanged?.call();
          }
        case TaskDestinationChoice.recall:
          final access = widget.memoryAccess;
          if (access == null || access() == null || !current()) return;
          final target = remote, path = _path;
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
              device: target != null && isOwnedNine(target) && path != null
                  ? (device: target, path: path)
                  : null,
              current: () =>
                  current() &&
                  remote == target &&
                  _path == path &&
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
          _updateTask(() => _dispatching = false);
          await projectTools(flow: livePlan.flow);
        case TaskDestinationChoice.tools:
          _updateTask(() => _dispatching = false);
          await projectTools();
        case TaskDestinationChoice.sales:
          _updateTask(() => _dispatching = false);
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
          _updateTask(() => _dispatching = false);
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
          _updateTask(() => _dispatching = false);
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
          _updateTask(() => _dispatching = false);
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
            missionMemory: _missionMemory(project),
            preferredDevice: remote,
            source: serviceSource,
          );
          if (mounted) _updateTask(() => serviceRevision++);
          if (issue != null) notify(issue);
      }
    } finally {
      if (mounted && _dispatching) _updateTask(() => _dispatching = false);
    }
  }
}
