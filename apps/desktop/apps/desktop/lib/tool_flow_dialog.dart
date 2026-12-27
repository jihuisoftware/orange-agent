part of 'extensions_panel.dart';

class ToolFlowDialog extends StatefulWidget {
  const ToolFlowDialog({
    super.key,
    required this.gateway,
    required this.scope,
    required this.current,
    this.seed,
    this.focus,
  });
  final ChatGateway gateway;
  final StudioToolScope scope;
  final bool Function() current;
  final ToolFlowIntent? seed;
  final String? focus;
  @override
  State<ToolFlowDialog> createState() => _FlowState();
}

class _FlowState extends State<ToolFlowDialog> with WidgetsBindingObserver {
  String get handle => widget.gateway.handle;
  StudioToolScope get scope => widget.scope;
  final request = TextEditingController();
  final material = TextEditingController();
  List<ExtensionPlugin> catalog = [];
  List<LocalSkillChoice> skills = [];
  List<ExtensionFlow> history = [];
  List<FlowBinding> steps = [];
  LocalSkillChoice? skill;
  String? notice, runId, modelRequest, summary;
  int epoch = 0, approved = 0, offset = 0;
  bool busy = false, closed = false, watching = false, skillNeeded = false;
  List<ExtensionReview> reviews = [];
  final answers = <(ExtensionPlugin, String, String)>[];
  Timer? watch, expiry;
  bool get locked => busy || closed || reviews.isNotEmpty || answers.isNotEmpty;
  bool live(int n) => mounted && !closed && epoch == n && widget.current();
  ExtensionFlow? get run => history.where((r) => r.id == runId).firstOrNull;
  ExtensionPlugin? plugin(FlowBinding binding) =>
      catalog.where((p) => flowBinding(p) == binding).firstOrNull;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(reload(seed: widget.seed));
    watch = Timer.periodic(
      const Duration(seconds: 2),
      (_) => unawaited(check()),
    );
  }

  Future<void> verify(int n) async {
    if (!live(n)) throw StateError('inactive');
    await validateStudioToolScope(handle: handle, scope: scope);
    if (!live(n)) throw StateError('stale');
  }

  Future<void> visible(int n) async {
    await verify(n);
    if (answers.isNotEmpty) {
      await checkExtensionFlowOutput(
        handle: handle,
        scope: scope,
        id: runId!,
        outputId: answers.last.$2,
      );
      if (!live(n)) throw StateError('inactive');
    }
  }

  Future<void> check() async {
    if (!mounted || closed || watching) return;
    if (!widget.current()) {
      hide();
      return;
    }
    watching = true;
    final n = epoch;
    try {
      if (busy) {
        await verify(n);
      } else {
        await visible(n);
      }
    } catch (_) {
      if (mounted && epoch == n) hide();
    } finally {
      watching = false;
    }
  }

  Future<void> discard(String id) async {
    try {
      await discardExtensionCall(handle: handle, id: id);
    } catch (_) {
      /* No retry. Tickets also expire in the host. */
    }
  }

  Future<void> stopModel(String id) async {
    try {
      await widget.gateway.cancelLocal(id);
    } catch (_) {
      /* Keep any reservation unknown. */
    }
  }

  void forget() {
    expiry?.cancel();
    for (final id in {
      ...reviews.map((r) => r.id),
      ...answers.map((a) => a.$2),
    }) {
      unawaited(discard(id));
    }
    if (modelRequest case final id?) unawaited(stopModel(id));
    modelRequest = null;
    approved = 0;
    reviews = [];
    answers.clear();
    material.clear();
    summary = null;
  }

  void hide() {
    if (!mounted || closed) return;
    setState(() {
      epoch++;
      closed = true;
      busy = false;
      forget();
      request.clear();
      steps = [];
      history = [];
      skill = null;
      skills = [];
      catalog = [];
      watch?.cancel();
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) hide();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    epoch++;
    closed = true;
    watch?.cancel();
    forget();
    request.dispose();
    material.dispose();
    super.dispose();
  }

  Future<void> perform(Future<void> Function(int) work) async {
    if (!mounted || busy || closed || !widget.current()) return;
    final n = ++epoch;
    setState(() {
      busy = true;
      notice = null;
    });
    try {
      await verify(n);
      await work(n);
      await visible(n);
    } catch (e) {
      if (!mounted || epoch != n) return;
      final sensitive = reviews.isNotEmpty || answers.isNotEmpty;
      if (sensitive) reset();
      notice = toolProblem(e);
      try {
        await verify(n);
        final rows = await extensionFlows(handle: handle, scope: scope);
        if (live(n)) history = scopedRows(rows);
      } catch (_) {
        if (mounted && epoch == n) hide();
      }
    } finally {
      if (mounted && epoch == n) {
        if (live(n)) {
          setState(() => busy = false);
        } else {
          hide();
        }
      }
    }
  }

  List<ExtensionFlow> scopedRows(List<ExtensionFlow> rows) =>
      widget.focus == null
      ? rows
      : rows.where((row) => row.id == widget.focus).toList();

  Future<void> records(int n) async {
    final rows = await extensionFlows(handle: handle, scope: scope);
    await verify(n);
    history = scopedRows(rows);
  }

  Future<void> reload({ToolFlowIntent? seed}) => perform((n) async {
    final plugins = await listExtensions(handle: handle);
    final choices = await listLocalSkills(handle: handle);
    await records(n);
    if (!live(n)) return;
    catalog = plugins.where((p) => flowBinding(p) != null).toList();
    skills = choices.where((s) => s.enabled && s.tools.isEmpty).toList();
    if (seed != null) propose(seed);
  });

  void change(VoidCallback update) {
    if (!busy && !closed && mounted && widget.current()) setState(update);
  }

  bool canDispatch(int n) =>
      live(n) &&
      ModalRoute.of(context)?.isCurrent == true &&
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;

  void propose(ToolFlowIntent intent) {
    final unresolved = <String>[];
    final plan = <FlowBinding>[];
    for (final name in intent.names) {
      final matches = catalog.where((p) => p.tool.name == name);
      if (matches.length != 1) {
        unresolved.add(flowLabel(name));
      } else {
        plan.add(flowBinding(matches.single)!);
      }
    }
    reset();
    skillNeeded = intent.summary;
    final defaults = skills.where((s) => s.skillId == 'orange.text-summary');
    if (skillNeeded && defaults.length == 1) skill = defaults.single;
    if (unresolved.isNotEmpty) {
      notice = '缺少插件或存在多个来源，请手动确认全部步骤。${unresolved.join("、")}';
    } else {
      steps = plan;
      if (plan.isEmpty) notice = '未识别明确的工具步骤，请手动选择。';
    }
  }

  void reset() {
    forget();
    steps = [];
    skill = null;
    skillNeeded = false;
    runId = null;
    offset = 0;
    notice = null;
  }

  void restore(ExtensionFlow flow, {required bool resume}) {
    if (locked) return;
    final choice = skills
        .where(
          (s) =>
              s.digest == flow.skillDigest && s.revision == flow.skillRevision,
        )
        .firstOrNull;
    if (flow.steps.any((b) => plugin(b) == null) ||
        flow.skillDigest != null && choice == null) {
      setState(() => notice = '插件或模板版本已变化，不能复用旧计划。');
      return;
    }
    setState(() {
      reset();
      request.clear();
      if (resume) {
        runId = flow.id;
        offset = flow.completed;
      }
      steps = flow.steps.toList();
      skill = choice;
      skillNeeded = choice != null;
      notice = resume ? '请重新提供原资料，只预览尚未派发的步骤。' : '已复制步骤，请另行填写资料。没有复制输入或批准。';
    });
  }

  Future<void> preview() => perform((n) async {
    final input = material.text;
    if (ModelNeed.requiresLocal(input)) {
      throw const FormatException(ModelNeed.privateNotice);
    }
    if (input.trim().isEmpty || utf8.encode(input).length > 16000) {
      throw const FormatException('请填写 1 至 16000 字节的文本资料。');
    }
    final id = runId ?? freshFlowId();
    final proposed = await reviewExtensionFlow(
      handle: handle,
      scope: scope,
      id: id,
      steps: steps,
      skillDigest: skill?.digest,
      skillRevision: skill?.revision,
      material: input,
    );
    if (!live(n)) {
      for (final entry in proposed) {
        unawaited(discard(entry.id));
      }
      return;
    }
    reviews = proposed;
    runId = id;
    if (proposed.isEmpty || proposed.length != steps.length - offset) {
      throw const FormatException('预览步骤不完整，已停止。');
    }
    for (final (i, item) in proposed.indexed) {
      final step = steps[i + offset];
      final body = jsonDecode(item.arguments);
      if (flowBinding(item.plugin) != step ||
          item.media != null ||
          body is! Map ||
          body.length != 1 ||
          body[step.field] != input) {
        throw const FormatException('参数或版本不一致，已停止。');
      }
    }
    await records(n);
    if (!live(n)) return;
    if (run?.completed != offset || run?.state != 'ready') {
      throw const FormatException('工作流进度有变化，请核对。');
    }
    material.clear();
    request.clear();
    approved = 0;
    expiry = Timer(const Duration(seconds: 115), hide);
  });

  Future<void> execute() => perform((n) async {
    final batch = reviews;
    final count = approved;
    if (batch.isEmpty || count < 1 || count > batch.length) return;
    for (final entry in batch.take(count)) {
      await verify(n);
      if (!canDispatch(n)) {
        if (mounted) hide();
        return;
      }
      final reply = await confirmExtensionCall(
        handle: handle,
        id: entry.id,
        digest: entry.digest,
        scope: scope,
      );
      if (!live(n)) {
        unawaited(discard(entry.id));
        return;
      }
      final value = reply.text.trim().isEmpty
          ? reply.structured ?? ''
          : reply.text;
      if (reply.id != entry.id ||
          reply.pin != entry.plugin.tool.pin ||
          reply.revision != entry.plugin.revision ||
          reply.media != null ||
          reply.bytes.isNotEmpty ||
          value.trim().isEmpty) {
        throw const FormatException('返回值与本步不符。后续步骤已停止，请查阅原记录。');
      }
      answers.add((entry.plugin, reply.id, value));
      await visible(n);
      if (!live(n)) return;
    }
    for (final entry in batch.skip(count)) {
      await discard(entry.id);
    }
    if (!live(n)) return;
    reviews = [];
    approved = 0;
    await records(n);
    if (!live(n)) return;
    if (run?.completed != offset + count) {
      throw const FormatException('请核对原工作流记录。');
    }
    notice = count == batch.length ? '插件步骤已执行。' : '已在所选步骤后暂停。再次继续需单独授权。';
  });

  Future<void> summarize() => perform((n) async {
    final s = skill!;
    final answer = answers.last;
    await visible(n);
    if (!live(n)) return;
    final String model;
    try {
      model = (await widget.gateway.localModel()).modelId;
    } catch (_) {
      if (live(n)) notice = '本机模型不可用，没有发起摘要。';
      return;
    }
    if (!live(n)) return;
    final id = await widget.gateway.prepareLocal();
    if (!canDispatch(n)) {
      unawaited(stopModel(id));
      if (mounted) hide();
      return;
    }
    modelRequest = id;
    final result = await completeExtensionFlow(
      handle: handle,
      scope: scope,
      id: runId!,
      outputId: answer.$2,
      skillDigest: s.digest,
      skillRevision: s.revision,
      requestId: id,
      modelId: model,
    );
    if (!live(n)) return;
    modelRequest = null;
    await records(n);
    if (!live(n)) return;
    if (run?.state != 'completed') {
      throw const FormatException('未确认摘要结果，请核对记录。');
    }
    summary = result;
  });

  Future<void> cancel(ExtensionFlow flow) => perform((n) async {
    await cancelExtensionFlow(handle: handle, scope: scope, id: flow.id);
    if (!live(n)) return;
    if (runId == flow.id) reset();
    await records(n);
  });

  @override
  Widget build(BuildContext context) => view(context);
}
