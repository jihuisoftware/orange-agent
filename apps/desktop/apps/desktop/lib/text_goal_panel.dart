import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;

import 'personal_navigation.dart';
import 'personal_task.dart';
import 'text_goal_session.dart';

import 'chat_gateway.dart';

import 'dart:typed_data';

import 'external_models.dart';
import 'provider_manager.dart';
import 'src/rust/api/studio.dart' show StudioContext;
import 'text_goal.dart';
import 'goal_journal.dart';
import 'goal_rules.dart';
import 'guided_goal.dart';
import 'goal_device_picker.dart';
import 'goal_device_planner.dart';
import 'owned_model.dart';
import 'owned_run_dialog.dart' show OwnedRunDialog, planStateLabel;
import 'mission_driver.dart';
import 'mission_export.dart';
import 'mission_panel.dart';
import 'src/rust/api/goals.dart'
    show GoalSummary, GoalOrigin, GoalExecution, GoalRules, goalExecutionDevice;
import 'src/rust/api/host.dart' show BridgeError;

class TextGoalPanel extends StatelessWidget {
  const TextGoalPanel({
    super.key,
    required this.gateway,
    this.journal,
    this.session,
    this.missions,
    this.toWorkspaceDraft,
    this.revealOrigin,
  });
  final Future<bool> Function(GoalOrigin origin)? revealOrigin;
  final GoalJournal? journal;
  final TextGoalSession? session;
  final bool Function(String)? toWorkspaceDraft;
  final ChatGateway gateway;
  final MissionDriver? missions;
  @override
  Widget build(BuildContext context) => _GoalView(
    key: ValueKey((gateway.handle, journal?.handle, session)),
    panel: this,
  );
}

class _GoalView extends StatefulWidget {
  const _GoalView({super.key, required this.panel});
  final TextGoalPanel panel;
  @override
  State<_GoalView> createState() => _TextGoalPanelState();
}

class _TextGoalPanelState extends State<_GoalView> with WidgetsBindingObserver {
  final task = TextEditingController(),
      check = TextEditingController(),
      plan = TextEditingController();
  late final TextGoal goal = TextGoal(
    widget.panel.gateway,
    journal: widget.panel.journal,
  );
  late bool save = widget.panel.journal != null;
  int epoch = 0;
  bool opened = false, fromStudio = false, edited = false;
  List<String>? studioOutline;
  GoalOrigin? source;
  bool returning = false, delivering = false;
  TextGoalSession? get session {
    final s = widget.panel.session;
    final handle = widget.panel.gateway.handle;
    if (widget.panel.journal?.handle != handle || s?.matches(handle) != true) {
      return null;
    }
    return s;
  }

  DialogRoute<void>? transfer;

  void closeTransfer() {
    final route = transfer;
    transfer = null;
    if (route == null) return;
    scheduleMicrotask(() {
      if (route.isActive) route.navigator?.removeRoute(route);
    });
  }

  Future<void> guidedPlan() async {
    final source = goal.reviewable;
    final service = widget.panel.gateway;
    if (source == null ||
        widget.panel.journal?.handle != service.handle ||
        transfer != null ||
        source.execution != null ||
        goal.waitingForPlan ||
        (source.guide == null && goal.uncertain)) {
      return;
    }
    final ticket = epoch;
    final text = plan.text;
    bool current() =>
        mounted &&
        ticket == epoch &&
        goal.savedRevision == source.revision &&
        widget.panel.gateway.handle == service.handle &&
        plan.text == text;
    final route = DialogRoute<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => GuidedGoalDialog(
        gateway: service,
        original: source,
        plan: text,
        current: current,
      ),
    );
    transfer = route;
    try {
      await Navigator.of(context).push(route);
    } finally {
      if (transfer == route) transfer = null;
    }
    if (!current()) return;
    await goal.refreshExecution(source.id);
    if (!mounted || ticket != epoch || goal.savedId != source.id) return;
    if (goal.guided) {
      plan.text = goal.proposal;
      session?.forget(source.id);
      setState(() => edited = false);
    }
  }

  Future<void> devicePlan() async {
    final id = goal.savedId,
        revision = goal.savedRevision,
        handle = widget.panel.gateway.handle;
    final run = goal.execution;
    if (transfer != null ||
        id == null ||
        revision == null ||
        widget.panel.journal?.handle != handle ||
        goal.syncing ||
        (run == null &&
            (goal.phase != GoalPhase.review ||
                goal.uncertain ||
                plan.text != goal.proposal))) {
      return;
    }
    final ticket = epoch;
    final existing = run == null
        ? null
        : goalExecutionDevice(handle: handle, id: id, revision: revision);
    final route = DialogRoute<void>(
      context: context,
      builder: (_) => run != null && existing != null
          ? FutureBuilder(
              future: existing,
              builder: (ctx, snapshot) {
                final device = snapshot.data;
                if (device != null && device.peer == run.peer) {
                  return OwnedRunDialog(
                    handle: handle,
                    device: device,
                    target: (id: run.runId, fingerprint: run.fingerprint),
                    toWorkspaceDraft: widget.panel.toWorkspaceDraft,
                  );
                }
                return AlertDialog(
                  content: snapshot.connectionState != ConnectionState.done
                      ? const LinearProgressIndicator()
                      : const Text('原设备或来源已不可用。未切换设备或重新提交。'),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(ctx),
                      child: const Text('关闭'),
                    ),
                  ],
                );
              },
            )
          : GoalDevicePicker(
              handle: handle,
              id: id,
              revision: revision,
              toWorkspaceDraft: widget.panel.toWorkspaceDraft,
            ),
    );
    transfer = route;
    await Navigator.of(context).push(route);
    if (transfer != route) return;
    transfer = null;
    if (!mounted || epoch != ticket || goal.savedId != id) return;
    await goal.refreshExecution(id);
    if (!mounted || epoch != ticket || goal.savedId != id) return;
    if (goal.execution != null) {
      session?.forget(id);
      setState(() => edited = false);
    }
  }

  Widget progressOnDevice(GoalExecution run) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(
        '${ownedModelLabel(run.modelSha256)} · ${planStateLabel(run.state)}',
      ),
      Text(
        '已完成 ${run.completed}/${run.total} 步 · 总输出上限 ${run.tokenLimit} tokens',
      ),
      Text('设备计划 ${run.runId}', style: Theme.of(context).textTheme.bodySmall),
      if (run.validation case final report?)
        Text(
          report == 'passed'
              ? '定稿检查通过，请核对内容。'
              : '检查未通过 · ${report.split(",").map((e) => goalIssueLabel(e, goal.delivery?.rules)).join("、")}',
        ),
      const SizedBox(height: 8),
      if (run.state == 'not_admitted')
        OutlinedButton(
          onPressed: goal.reopenRefusedPlan,
          child: const Text('原计划未入队，重新编辑'),
        )
      else if (!const {
        'expired',
        'deleted',
        'unavailable',
      }.contains(run.state)) ...[
        const Text('这里只显示本机记录。打开后可以同步原任务，不会重复执行。'),
        FilledButton.tonalIcon(
          key: const ValueKey('goal-device-status'),
          onPressed: devicePlan,
          icon: const Icon(Icons.devices_outlined),
          label: const Text('查看原设备计划'),
        ),
      ],
    ],
  );

  Future<void> planWithDevice({bool create = false}) async {
    final service = widget.panel.gateway;
    if (transfer != null ||
        listing ||
        goal.busy ||
        goal.syncing ||
        widget.panel.journal?.handle != service.handle) {
      return;
    }
    if (create) {
      if (!save || goal.phase != GoalPhase.draft) return;
      await begin(manual: true);
    }
    if (!mounted || edited || plan.text.isNotEmpty) return;
    final source = goal.planningSource;
    if (source == null ||
        (!goal.waitingForPlan &&
            (source.pending != null ||
                source.planning != null ||
                source.modelId != null ||
                source.proposal.isNotEmpty))) {
      return;
    }
    final n = epoch;
    bool current() =>
        mounted &&
        n == epoch &&
        goal.planningSource?.revision == source.revision &&
        widget.panel.gateway.handle == service.handle &&
        !edited &&
        plan.text.isEmpty;
    final route = DialogRoute<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) =>
          GoalDevicePlanner(gateway: service, source: source, current: current),
    );
    transfer = route;
    try {
      await Navigator.of(context).push(route);
    } finally {
      if (transfer == route) transfer = null;
    }
    if (!current()) return;
    await goal.refreshPlanning(source.id);
    if (mounted && n == epoch && goal.savedId == source.id) {
      plan.text = goal.proposal;
      session?.forget(source.id);
      setState(() => edited = false);
    }
  }

  void rememberDraft() {
    // Imported text stays in this view until explicitly saved. Never put
    // project-scoped text in the profile-wide unsaved editor.
    if (save && source == null) session?.remember(task.text, check.text);
  }

  void rememberPlan(String text) {
    final id = goal.savedId, revision = goal.savedRevision;
    if (id != null && revision != null) {
      session?.edit((id: id, revision: revision), text, goal.proposal);
      final dirty = text != goal.proposal;
      if (edited != dirty) setState(() => edited = dirty);
    }
  }

  Future<void> externalStep({bool planning = false}) async {
    final api = widget.panel.gateway;
    final ticket = epoch;
    final initial = goal.reviewable;
    final before = plan.text;
    if (initial == null ||
        !goal.canUseExternal ||
        widget.panel.journal?.handle != api.handle) {
      return;
    }
    bool live() => mounted && ticket == epoch && goal.savedId == initial.id;
    try {
      final book = await ProviderBook.load(api.handle);
      if (!live() || !mounted) return;
      final choice = await showDialog<SavedModel>(
        context: context,
        builder: (_) => ProviderManager(api, book, only: initial.modelId),
      );
      if (choice == null || !live()) return;
      final current = await ProviderBook.load(api.handle);
      final model = current.find(choice.id);
      if (!live() ||
          initial.revision != goal.savedRevision ||
          before != plan.text ||
          model == null) {
        return;
      }
      final freeze = !planning && initial.steps.isEmpty;
      if (freeze) {
        if (!mounted) return;
        final yes = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('锁定计划并预览第一步？'),
            scrollable: true,
            content: Text('锁定后不能再编辑步骤。每次只执行单独批准的一步。\n\n$before'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('锁定并预览'),
              ),
            ],
          ),
        );
        if (!live() || yes != true || initial.revision != goal.savedRevision) {
          return;
        }
      }
      await goal.externalStep(freeze ? before : null, (g, valid) {
        if (!mounted || !live()) return Future.value(false);
        return runExternalWork(
          context: context,
          api: api,
          book: current,
          model: model,
          record: g.id,
          revision: g.revision,
          goal: true,
          selection: StudioContext(
            ordinals: Uint32List(0),
            protocol: model.provider.protocol,
            outputLimit: model.provider.limit,
          ),
          active: () => valid() && live(),
        );
      });
      if (live() && planning && goal.phase == GoalPhase.review) {
        plan.text = goal.proposal;
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(providerError(e))));
      }
    }
  }

  Future<void> storePlan() async {
    final ticket = epoch;
    final id = goal.savedId;
    await goal.savePlan(plan.text);
    if (!mounted || ticket != epoch || id == null) return;
    if (goal.savedId != id || plan.text == goal.proposal) {
      session?.forget(id);
      setState(() => edited = false);
    }
  }

  Future<void> editRules() async {
    final original = goal.planningSource;
    if (transfer != null || original == null || goal.uncertain) return;
    final ticket = epoch;
    GoalRules? rules;
    bool changed = false;
    final route = DialogRoute<void>(
      context: context,
      builder: (ctx) => GoalRulesDialog(
        initial: original.delivery?.rules,
        criterion: goal.requiredText,
        save: (v) {
          rules = v;
          changed = true;
          Navigator.pop(ctx);
        },
      ),
    );
    transfer = route;
    await Navigator.of(context).push(route);
    if (transfer != route) return;
    transfer = null;
    if (!mounted ||
        ticket != epoch ||
        !changed ||
        !identical(goal.planningSource, original)) {
      return;
    }
    await goal.configure(rules);
    if (mounted && ticket == epoch && goal.savedId == original.id) {
      rememberPlan(plan.text);
    }
  }

  void backToDraft() {
    if (!opened) {
      clear();
      return;
    }
    setState(() {
      hideList();
      opened = false;
      edited = false;
      fromStudio = false;
      plan.clear();
      goal.reset();
    });
  }

  bool listing = false;
  bool collaborating = false;
  GoalLink? missionLink;
  List<String> seed = const [];
  void collaboration({bool fromPlan = false}) {
    try {
      final steps = fromPlan ? TextGoal.parse(plan.text) : const <String>[];
      setState(() {
        hideList();
        missionLink = null;
        seed = steps;
        collaborating = true;
      });
    } on FormatException catch (e) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(e.message)));
    }
  }

  String? listError;
  List<GoalSummary>? records;

  void hideList() {
    epoch++;
    records = null;
    listError = null;
    listing = false;
  }

  Future<void> showList() async {
    if (listing || goal.syncing || goal.busy) return;
    final ticket = ++epoch;
    setState(() {
      listing = true;
      listError = null;
      records = null;
    });
    try {
      final rows = await widget.panel.journal!.list();
      if (mounted && ticket == epoch) {
        session?.reconcile(widget.panel.gateway.handle, rows);
        setState(() => records = rows);
      }
    } catch (_) {
      if (mounted && ticket == epoch) {
        setState(() => listError = '无法读取本机记录，请检查本机存储。');
      }
    } finally {
      if (mounted && ticket == epoch) setState(() => listing = false);
    }
  }

  Future<void> openGoal(GoalLink link, {bool studio = false}) async {
    if (goal.busy || goal.syncing || goal.phase != GoalPhase.draft) return;
    final ticket = ++epoch;
    setState(() {
      records = null;
      listError = null;
      fromStudio = studio;
      edited = false;
    });
    await goal.reopen(link.id, revision: link.revision);
    if (!mounted || ticket != epoch) return;
    if (goal.savedId != link.id || goal.savedRevision != link.revision) {
      session?.forget(link.id);
      return;
    }
    final savedEdit = goal.phase == GoalPhase.review
        ? session?.edited(link)
        : null;
    setState(() {
      opened = true;
      edited = savedEdit != null;
      plan.text = savedEdit ?? goal.proposal;
    });
  }

  Future<void> remove(GoalSummary item) async {
    final ticket = epoch;
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('删除这条本机目标？'),
        content: Text(
          item.execution == null
              ? '目标、计划和已保存的步骤结果将一起删除，无法恢复。'
              : '删除后无法再取回设备回答。已提交的设备计划不会自动取消。如需停止执行或删除设备结果，请先在设备计划里处理。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('返回'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('确认删除'),
          ),
        ],
      ),
    );
    if (!mounted || ticket != epoch || ok != true) return;
    setState(() {
      listing = true;
      records = null;
    });
    try {
      await widget.panel.journal!.delete(item);
      if (!mounted || ticket != epoch) return;
      session?.forget(item.id);
      listing = false;
      await showList();
    } catch (_) {
      if (mounted && ticket == epoch) {
        setState(() {
          listing = false;
          listError = '删除未确认，请重新读取记录后核对。';
        });
      }
    }
  }

  Widget history() {
    final rows = records;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TextButton.icon(
          onPressed: listing || goal.syncing
              ? null
              : rows == null
              ? showList
              : () => setState(hideList),
          icon: const Icon(Icons.history),
          label: Text(rows == null ? '查看已保存目标' : '收起已保存目标'),
        ),
        if (listing) const LinearProgressIndicator(),
        if (listError != null) Text(listError!),
        if (rows != null) ...[
          if (rows.isEmpty) const Text('本机暂无已保存的目标。'),
          for (final row in rows)
            ListTile(
              key: ValueKey('saved-${row.id}'),
              title: Text(
                row.title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text(
                '${row.execution != null
                    ? planStateLabel(row.execution!.state)
                    : row.uncertain
                    ? "结果未确认"
                    : row.accepted
                    ? "已验收"
                    : row.total == 0
                    ? "计划草稿"
                    : row.completed == row.total
                    ? "待验收"
                    : "已暂停"} · ${row.completed}/${row.total} 步 · ${PersonalTask.goalLabel(row.id)}${row.origin == null ? "" : " · 会话关联"}',
              ),
              onTap: () => openGoal((id: row.id, revision: row.revision)),
              trailing: IconButton(
                onPressed: () => remove(row),
                tooltip: '删除本机目标',
                icon: const Icon(Icons.delete_outline),
              ),
            ),
          const Divider(),
        ],
      ],
    );
  }

  Future<void> begin({required bool manual, List<String>? outline}) async {
    opened = false;
    edited = false;
    fromStudio = source != null;
    final description = task.text;
    final criterion = check.text;
    setState(hideList);
    final ticket = epoch;
    await goal.plan(
      description,
      criterion,
      manual: manual,
      save: save,
      origin: source,
    );
    if (mounted && epoch == ticket && goal.savedId != null) {
      session?.remember('', '');
      task.clear();
      check.clear();
    }
    if (mounted && epoch == ticket && goal.phase == GoalPhase.review) {
      plan.text = outline?.join('\n') ?? goal.proposal;
      if (outline != null) rememberPlan(plan.text);
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final previous = session?.draft;
    if (previous != null) {
      task.text = previous.$1;
      check.text = previous.$2;
    }
    final input = session?.takeStudioInput(widget.panel.gateway.handle);
    if (input != null) {
      studioOutline = input.outline;
      source = input.origin;
      task.text = input.text;
      fromStudio = true;
    }
    final target = session?.take(widget.panel.gateway.handle);
    if (target != null) {
      if (!target.mission) {
        unawaited(openGoal(target.link, studio: true));
      } else if (widget.panel.missions?.handle == widget.panel.gateway.handle) {
        missionLink = target.link;
        collaborating = true;
      }
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    closeTransfer();
    goal.dispose();
    task.dispose();
    check.dispose();
    plan.dispose();
    super.dispose();
  }

  void clear() {
    studioOutline = null;
    source = null;
    delivering = false;
    closeTransfer();
    hideList();
    collaborating = false;
    missionLink = null;
    opened = false;
    fromStudio = false;
    edited = false;
    seed = const [];
    task.clear();
    check.clear();
    plan.clear();
    goal.reset();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) setState(clear);
  }

  Future<void> deliver({String? extension}) async {
    if (delivering ||
        returning ||
        goal.phase != GoalPhase.accepted ||
        !goal.verified) {
      return;
    }
    final accepted = goal.acceptedCheckpoint;
    final journal = widget.panel.journal;
    final finalText = goal.outputs.last;
    final ticket = epoch;
    bool current() =>
        mounted &&
        ticket == epoch &&
        goal.phase == GoalPhase.accepted &&
        identical(goal.acceptedCheckpoint, accepted);
    setState(() => delivering = true);
    String? notice;
    var stale = false;
    try {
      if (extension != null) {
        if (accepted == null || journal == null) return;
        final outcome = await FinalExport.saveGoal(
          shown: accepted,
          extension: extension,
          current: current,
          reload: () => journal.selected(accepted.id, accepted.revision),
        );
        stale = outcome == FinalExport.stale;
        notice = switch (outcome) {
          FinalExport.saved => '已保存 ${extension.toUpperCase()} 定稿。',
          FinalExport.cancelled => null,
          FinalExport.stale => '定稿已变化或不可用，未保存。',
          FinalExport.unknown => '保存结果未确认，请检查选定位置。不会自动重试。',
        };
      } else {
        if (accepted != null) {
          final fresh = await journal!.selected(accepted.id, accepted.revision);
          stale =
              !fresh.accepted ||
              fresh.origin != accepted.origin ||
              fresh.outputs.isEmpty ||
              fresh.outputs.last != finalText;
        }
        if (!current()) return;
        if (stale) {
          notice = '定稿已变化，未复制。';
        } else if (widget.panel.toWorkspaceDraft?.call(finalText) != true) {
          notice = '任务页已有草稿或正在执行，请先处理原任务。';
        }
      }
    } on FormatException catch (e) {
      notice = e.message;
    } on BridgeError {
      stale = true;
      notice = '无法确认原目标或项目权限，已停止交付。';
    } catch (_) {
      notice = '无法确认操作结果，请核对原记录。不会自动重试。';
    } finally {
      if (mounted && current()) {
        setState(() {
          delivering = false;
          if (stale) clear();
        });
        if (notice != null) {
          ScaffoldMessenger.maybeOf(context)
              ?.showSnackBar(SnackBar(content: Text(notice)));
        }
      }
    }
  }

  Future<void> returnToStudio() async {
    if (returning || delivering || goal.busy || goal.syncing) return;
    final origin = goal.origin ?? (opened ? null : source);
    final reveal = widget.panel.revealOrigin;
    if (origin != null && reveal != null) {
      final ticket = epoch;
      setState(() => returning = true);
      final ok = await reveal(origin);
      if (!mounted) return;
      setState(() => returning = false);
      if (ticket != epoch || goal.busy || goal.syncing) return;
      if (!ok) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('暂时无法打开原会话，请核对工作台草稿、会话状态和项目权限。')),
        );
        return;
      }
    }
    if (mounted) PersonalNavigation.jumpTo(context, PersonalSection.studio);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: goal,
    builder: (context, _) {
      if (collaborating && widget.panel.missions != null) {
        return MissionPanel(
          driver: widget.panel.missions!,
          initial: missionLink,
          revealOrigin: widget.panel.revealOrigin,
          close: () => setState(() {
            collaborating = false;
            missionLink = null;
          }),
          returnToStudio: missionLink == null
              ? null
              : () =>
                    PersonalNavigation.jumpTo(context, PersonalSection.studio),
          objective: missionLink != null
              ? ''
              : seed.isEmpty
              ? task.text
              : goal.objective,
          requiredText: missionLink != null
              ? ''
              : seed.isEmpty
              ? check.text
              : goal.requiredText,
          instructions: seed,
          toWorkspaceDraft: widget.panel.toWorkspaceDraft,
        );
      }
      final phase = goal.phase;
      final outputs = goal.outputs;
      return Card(
        child: Padding(
          padding: const EdgeInsets.all(18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text('本机文本目标', style: Theme.of(context).textTheme.titleLarge),
                  if (fromStudio || goal.origin != null)
                    TextButton.icon(
                      key: const ValueKey('goal-back-studio'),
                      onPressed:
                          goal.syncing || goal.busy || returning || delivering
                          ? null
                          : returnToStudio,
                      icon: const Icon(Icons.arrow_back),
                      label: Text(goal.origin != null ? '回到原会话' : '返回工作台'),
                    ),
                ],
              ),
              const SizedBox(height: 6),
              const Text(
                '本机写作不访问工作区或网络。可另选个人设备，逐步批准后发送独立计划。离开本页或切到后台会停止等待，保留已保存的进度。',
              ),
              const SizedBox(height: 16),
              if (goal.syncing) ...[
                const LinearProgressIndicator(),
                const Text('正在核对本机进度…'),
              ] else if (phase == GoalPhase.draft) ...[
                if (widget.panel.missions case final driver?)
                  ListenableBuilder(
                    listenable: driver,
                    builder: (context, _) {
                      final count = driver.rows
                          .where((r) => r.state == 'active')
                          .length;
                      return Align(
                        alignment: Alignment.centerLeft,
                        child: FilledButton.tonalIcon(
                          key: const ValueKey('open-missions'),
                          icon: const Icon(Icons.account_tree_outlined),
                          label: Text(
                            count == 0
                                ? '多 Agent 协作'
                                : '多 Agent 协作 · $count 个已启用',
                          ),
                          onPressed: listing ? null : () => collaboration(),
                        ),
                      );
                    },
                  ),
                if (widget.panel.journal != null) history(),
                if (!listing && records == null) ...[
                  if (source != null && save)
                    const Text('保存后可从原会话继续。删除会话将一并删除关联目标。未保存的改动只在本页保留。'),
                  if (widget.panel.journal != null)
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('保存到本机'),
                      subtitle: Text(
                        save
                            ? '开始后保存目标、计划和每步回答，最多 32 个目标。未保存的编辑只在本窗口暂存，切到后台会清除。'
                            : '仅当前页面使用，离开后清除。',
                      ),
                      value: save,
                      onChanged: (v) => setState(() {
                        save = v;
                        if (save) {
                          rememberDraft();
                        } else {
                          session?.remember('', '');
                        }
                      }),
                    ),

                  TextField(
                    key: const ValueKey('goal-objective'),
                    onChanged: (_) {
                      rememberDraft();
                      if (studioOutline != null) {
                        setState(() => studioOutline = null);
                      }
                    },
                    controller: task,
                    minLines: 2,
                    maxLines: 6,
                    decoration: const InputDecoration(
                      labelText: '希望完成什么？',
                      hintText: '例如，起草一封简短的活动邀请邮件',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    key: const ValueKey('goal-criterion'),
                    onChanged: (_) => rememberDraft(),
                    controller: check,
                    decoration: const InputDecoration(
                      labelText: '最终文本必须包含的关键词（可选）',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 12,
                    children: [
                      if (studioOutline case final outline?)
                        FilledButton.tonal(
                          key: const ValueKey('goal-use-outline'),
                          onPressed: () =>
                              begin(manual: true, outline: outline),
                          child: Text(save ? '保存目标并编辑建议步骤' : '编辑建议步骤'),
                        ),
                      FilledButton(
                        onPressed: () => begin(manual: false),
                        child: const Text('生成计划'),
                      ),
                      if (save &&
                          widget.panel.journal?.handle ==
                              widget.panel.gateway.handle)
                        OutlinedButton.icon(
                          key: const ValueKey('goal-9b-plan'),
                          onPressed: () => planWithDevice(create: true),
                          icon: const Icon(Icons.devices_outlined),
                          label: const Text('保存目标并预览 9B 规划'),
                        ),
                      OutlinedButton(
                        onPressed: () => begin(manual: true),
                        child: const Text('自己写步骤'),
                      ),
                    ],
                  ),
                ],
              ] else ...[
                if (goal.savedId != null) ...[
                  const Text('已保存到本机'),
                  Text(
                    '目标编号 ${PersonalTask.goalLabel(goal.savedId!)}',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ],
                SelectableText(goal.objective),
                if (goal.requiredText.isNotEmpty)
                  Text('必须包含「${goal.requiredText}」'),
                if (goal.delivery case final checks?) ...[
                  Text(
                    '定稿检查 · ${goalRulesSummary(checks.rules, guidedDevice: goal.reviewable?.guide?.peer != null)}',
                  ),
                  if (checks.original != null)
                    ExpansionTile(
                      key: const ValueKey('goal-prior-output'),
                      title: Text(
                        '第一次回答 · ${checks.originalIssues.map((e) => goalIssueLabel(e, checks.rules)).join("、")}',
                      ),
                      children: [SelectableText(checks.original!)],
                    ),
                  if (goal.correcting && !goal.uncertain)
                    Text(
                      phase == GoalPhase.running
                          ? '正在纠正最后一步…'
                          : '第一次回答已保留，继续后只纠正最后一步。',
                    ),
                ],
                const Divider(height: 24),
              ],
              if (!goal.syncing && goal.execution != null)
                progressOnDevice(goal.execution!)
              else if (!goal.syncing && goal.guided) ...[
                guideProgress(goal.reviewable!),
                OutlinedButton.icon(
                  key: const ValueKey('goal-guide-open'),
                  onPressed: guidedPlan,
                  icon: const Icon(Icons.fact_check_outlined),
                  label: Text(
                    goal.uncertain
                        ? '核对逐步任务原记录'
                        : phase == GoalPhase.paused
                        ? '继续逐步任务'
                        : '查看步骤与摘录依据',
                  ),
                ),
              ] else if (!goal.syncing && goal.waitingForPlan) ...[
                const Text('上次设备规划尚未取得结果。只能核对原任务，或结束等待后手动填写。'),
                OutlinedButton(
                  key: const ValueKey('goal-9b-resume'),
                  onPressed: () => planWithDevice(),
                  child: const Text('查看原规划任务'),
                ),
              ] else if (!goal.syncing && goal.uncertain) ...[
                Text(
                  goal.steps.isEmpty
                      ? '原计划生成结果未确认。只能查询本机记录，不会重新请求。'
                      : '第 ${outputs.length + 1} 步结果未确认。保留已完成步骤，不会重新执行。',
                ),
                OutlinedButton(
                  key: const ValueKey('goal-check-original'),
                  onPressed: () async {
                    final id = goal.savedId;
                    await goal.checkOriginal();
                    if (mounted &&
                        goal.savedId == id &&
                        goal.phase == GoalPhase.review &&
                        !goal.uncertain) {
                      plan.text = goal.proposal;
                    }
                  },
                  child: const Text('核对原任务进度'),
                ),
              ],
              if (!goal.syncing &&
                  phase == GoalPhase.review &&
                  !goal.uncertain) ...[
                if (goal.planningSource?.planning case final receipt?)
                  Text(switch (receipt.state) {
                    'completed' => '自有 9B 提供了计划草稿。请逐行核对和修改，后续执行需要单独批准。',
                    'detached' => '已停止同步设备规划。请手动填写计划。',
                    _ => '原设备任务已结束，未取得计划。可以手动填写。',
                  })
                else if (!edited &&
                    !goal.uncertain &&
                    plan.text.isEmpty &&
                    goal.planningSource != null &&
                    goal.planningSource?.modelId == null)
                  OutlinedButton(
                    onPressed: () => planWithDevice(),
                    child: const Text('用已配对的 9B 规划'),
                  ),
                TextField(
                  key: const ValueKey('goal-proposal'),
                  onChanged: rememberPlan,
                  controller: plan,
                  minLines: 4,
                  maxLines: 10,
                  decoration: InputDecoration(
                    labelText: goal.savedId == null
                        ? '核对计划，每行一步，最多 5 步'
                        : '核对计划，每行一步，本机最多 12 步',
                    border: const OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
                if (widget.panel.missions != null)
                  OutlinedButton.icon(
                    icon: const Icon(Icons.account_tree_outlined),
                    onPressed: () => collaboration(fromPlan: true),
                    label: const Text('从此计划创建协作目标'),
                  ),
                if (edited && goal.savedId != null)
                  Text(
                    session == null
                        ? '计划有未保存的修改。'
                        : '计划有未保存的修改。只在本窗口暂存，切到后台或关闭后清除。',
                  ),
                if (goal.savedId != null) ...[
                  OutlinedButton.icon(
                    key: const ValueKey('goal-rules'),
                    onPressed: editRules,
                    icon: const Icon(Icons.rule_outlined),
                    label: Text(goal.delivery == null ? '设置定稿检查' : '调整定稿检查'),
                  ),
                  OutlinedButton(
                    onPressed: storePlan,
                    child: const Text('保存计划草稿'),
                  ),
                ],
                if (goal.savedId != null &&
                    goal.delivery?.rules.repairOnce != true &&
                    !goal.uncertain &&
                    widget.panel.journal?.handle == widget.panel.gateway.handle)
                  OutlinedButton.icon(
                    icon: const Icon(Icons.devices_outlined),
                    onPressed: edited ? null : devicePlan,
                    label: Text(edited ? '保存草稿后可交给设备' : '交给自有设备执行'),
                  ),
                if (goal.savedId != null)
                  ValueListenableBuilder<TextEditingValue>(
                    valueListenable: plan,
                    builder: (_, value, child) {
                      int count;
                      try {
                        count = TextGoal.parse(value.text, maximum: 12).length;
                      } on FormatException {
                        return const SizedBox.shrink();
                      }
                      final calls =
                          count +
                          (goal.delivery?.rules.repairOnce == true ? 1 : 0);
                      return Text(
                        '本机依次执行 $count 步，最多 $calls 次调用、${calls * 256} 个输出 tokens。较长的上一步结果按当前步骤选取原文，完整结果保留在本机。',
                      );
                    },
                  ),
                if (goal.savedId != null &&
                    widget.panel.journal?.handle == widget.panel.gateway.handle)
                  OutlinedButton.icon(
                    key: const ValueKey('goal-guide-start'),
                    onPressed: guidedPlan,
                    icon: const Icon(Icons.fact_check_outlined),
                    label: const Text('逐步执行 · 本机或自有 9B'),
                  ),
                if (ProviderBook.supported &&
                    goal.canUseExternal &&
                    widget.panel.journal?.handle == widget.panel.gateway.handle)
                  OutlinedButton.icon(
                    onPressed: () =>
                        externalStep(planning: plan.text.trim().isEmpty),
                    icon: const Icon(Icons.cloud_outlined),
                    label: Text(
                      plan.text.trim().isEmpty ? '用常用外部模型生成计划' : '用常用外部模型逐步执行',
                    ),
                  ),
                if (!goal.externalBound)
                  FilledButton(
                    onPressed: () => goal.run(plan.text),
                    child: Text(
                      goal.planningSource?.planning == null
                          ? '批准并依次执行'
                          : '批准后在本机依次执行',
                    ),
                  ),
              ],
              if (goal.steps.isNotEmpty) ...[
                Text('已完成 ${outputs.length} / ${goal.steps.length} 步'),
                const SizedBox(height: 10),
                for (final (i, title) in goal.steps.indexed) ...[
                  Text(
                    '${i + 1}. $title',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  if (i < outputs.length) SelectableText(outputs[i]),
                  const SizedBox(height: 14),
                ],
              ],
              if (goal.message != null) Text(goal.message!),
              if (goal.busy && !goal.syncing) ...[
                const LinearProgressIndicator(),
                TextButton(
                  onPressed: goal.pause,
                  child: Text(phase == GoalPhase.planning ? '停止生成计划' : '暂停执行'),
                ),
              ],
              if (ProviderBook.supported &&
                  goal.canUseExternal &&
                  phase == GoalPhase.paused &&
                  widget.panel.journal?.handle == widget.panel.gateway.handle)
                OutlinedButton.icon(
                  onPressed: () => externalStep(),
                  icon: const Icon(Icons.cloud_outlined),
                  label: Text('用常用外部模型执行第 ${outputs.length + 1} 步'),
                ),
              if (!goal.syncing &&
                  !goal.externalBound &&
                  phase == GoalPhase.paused &&
                  !goal.uncertain &&
                  !goal.guided)
                FilledButton(
                  onPressed: () => goal.run(),
                  child: Text(
                    goal.correcting
                        ? '继续纠正最后一步'
                        : '从第 ${outputs.length + 1} 步继续',
                  ),
                ),
              if (!goal.syncing && phase == GoalPhase.check) ...[
                Text(
                  goal.delivery != null
                      ? goal.verified
                            ? '定稿检查通过，请核对内容。'
                            : '定稿未通过 · ${goal.delivery!.issues.map((e) => goalIssueLabel(e, goal.delivery!.rules)).join("、")}。已停止执行。'
                      : !goal.verified
                      ? '关键词未通过，请检查结果。'
                      : goal.requiredText.isEmpty
                      ? '请自行核对内容。'
                      : '关键词检查通过，请核对内容。',
                ),
                FilledButton(
                  onPressed: goal.verified ? goal.accept : null,
                  child: const Text('确认结果符合目标'),
                ),
              ],
              if (phase == GoalPhase.accepted) ...[
                const Text('已确认完成'),
                if (defaultTargetPlatform == TargetPlatform.macOS &&
                    goal.acceptedCheckpoint != null) ...[
                  const Text('导出定稿只保存最后一步的正文，不附带计划和中间结果。'),
                  Wrap(
                    spacing: 8,
                    children: [
                      for (final ext in FinalExport.formats)
                        OutlinedButton.icon(
                          key: ValueKey('goal-export-$ext'),
                          onPressed: delivering || returning
                              ? null
                              : () => deliver(extension: ext),
                          icon: const Icon(
                            Icons.file_download_outlined,
                            size: 16,
                          ),
                          label: Text(ext.toUpperCase()),
                        ),
                    ],
                  ),
                ],
                if (widget.panel.toWorkspaceDraft != null) ...[
                  const Text('只将最终文本复制到空白任务草稿。不会启动任务、读取文件或继承工作区权限。'),
                  OutlinedButton.icon(
                    onPressed: delivering || returning ? null : () => deliver(),
                    icon: const Icon(Icons.drive_file_move_outline),
                    label: const Text('复制为本机任务草稿'),
                  ),
                ],
              ],
              if (!goal.busy && !goal.syncing && phase != GoalPhase.draft)
                TextButton(
                  onPressed: delivering || returning ? null : backToDraft,
                  child: Text(goal.savedId != null ? '返回新建页' : '清空并新建目标'),
                ),
            ],
          ),
        ),
      );
    },
  );
}
