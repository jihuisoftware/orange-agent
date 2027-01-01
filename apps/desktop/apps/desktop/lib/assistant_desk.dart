import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import 'assistant_model.dart';
import 'assistant_filter.dart';
import 'assistant_run.dart';
import 'external_models.dart';
import 'src/rust/api/host.dart' show BridgeError;
import 'src/rust/api/studio.dart';
import 'studio_markdown.dart';
import 'studio_routing.dart';

class AssistantDesk extends StatefulWidget {
  const AssistantDesk({
    super.key,
    required this.model,
    required this.scope,
    required this.goal,
    required this.current,
    required this.hasFolder,
    required this.desktop,
    required this.code,
    this.execute,
    this.reviewReport,
    this.resumeId,
    this.command,
    this.planOnOpen = false,
    this.memory,
    this.quote,
  });
  final AssistantModel model;
  final StudioToolScope scope;
  final String goal;
  final String? resumeId;
  final AssistantCommand? command;
  final bool planOnOpen;
  final WidgetBuilder? memory;
  final AssistantSource? quote;
  final bool Function() current;
  final bool hasFolder, desktop, code;
  final Future<void> Function(AssistantStage)? reviewReport;
  final Future<AssistantOutcome> Function(
    AssistantStep,
    String?,
    Future<void> Function(),
    String,
  )?
  execute;

  @override
  State<AssistantDesk> createState() => _Desk();
}

class _Desk extends State<AssistantDesk> with WidgetsBindingObserver {
  late final question = TextEditingController(text: widget.goal);
  final term = TextEditingController();
  String get handle => widget.model.api.handle;
  final hits = <AssistantSource>[];
  final picks = <AssistantSource>[];
  late final journal = AssistantJournal(
    widget.model,
    widget.scope,
    widget.goal,
  );
  bool loading = false;
  bool get original =>
      question.text == widget.goal &&
      journal.selected?.objective == widget.goal;
  Future<void> restore() async {
    loading = true;
    try {
      await journal.load();
      final exact = journal.versions
          .where((r) => r.id == widget.resumeId && r.objective == widget.goal)
          .firstOrNull;
      if (exact != null) journal.selected = exact;
    } catch (_) {
      error = '暂时无法读取任务，请重新打开原会话。';
      return;
    } finally {
      if (live) setState(() => loading = false);
    }
    final command = widget.command;
    // On re-entry show the original status only. A stale click must never
    // repeat a file selection, command, external call or model request.
    if (!live ||
        journal.selected?.objective == widget.goal ||
        widget.resumeId != null) {
      return;
    }
    if (command == null) {
      if (widget.planOnOpen && widget.model.available && !widget.model.remote) {
        await propose();
      }
      return;
    }
    await perform(() async {
      await journal.start(command: command);
      if (!live) return;
      await journal.adopt(command.proposal(widget.goal));
      if (!live) return;
      if (journal.stages.every((s) => s.step.permission == 'read')) {
        await readRemaining();
      } else {
        await executeStage(journal.stages.single);
        if (mounted &&
            live &&
            journal.stages.single.phase == 'waiting' &&
            ModalRoute.of(context)?.isCurrent == true) {
          Navigator.of(context).pop();
        }
      }
    });
  }

  String? answer, error;
  bool busy = false, closed = false;
  int ticket = 0;
  final observations = <AssistantStep, String>{};
  late final Timer guard;
  bool get live => mounted && !closed && widget.current();
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (widget.quote case final source?) {
      picks.add(source);
    } else if (widget.scope.sessionId != null) {
      unawaited(restore());
    }
    guard = Timer.periodic(const Duration(milliseconds: 500), (_) {
      if (!live) close();
    });
  }

  Route<dynamic>? overlay;
  Future<T?> inspect<T>({required WidgetBuilder builder}) async {
    if (!live || overlay != null) return null;
    final dialog = DialogRoute<T>(context: context, builder: builder);
    overlay = dialog;
    try {
      return await Navigator.of(context).push(dialog);
    } finally {
      overlay = null;
    }
  }

  void close() {
    if (!mounted || closed) return;
    closed = true;
    ticket++;
    final child = overlay;
    if (child != null && child.isActive) {
      child.navigator?.removeRoute(child);
    }
    final route = ModalRoute.of(context);
    if (route != null && route.isActive) {
      Navigator.of(context).removeRoute(route);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) close();
  }

  @override
  void dispose() {
    ticket++;
    guard.cancel();
    WidgetsBinding.instance.removeObserver(this);
    question.dispose();
    term.dispose();
    super.dispose();
  }

  Future<void> validate() async {
    if (!live) throw const FormatException('任务已关闭。');
    await validateStudioToolScope(handle: handle, scope: widget.scope);
    if (!live) throw const FormatException('原会话已变化。');
  }

  Future<void> perform(Future<void> Function() work) async {
    if (!live || busy || loading) return;
    setState(() {
      busy = true;
      error = null;
      answer = null;
    });
    final t = ++ticket;
    try {
      await validate();
      await work();
    } catch (e) {
      if (t == ticket && live) {
        hits.clear();
        picks.clear();
        answer = null;
        error = switch (e) {
          BridgeError(code: 'FILTER_INPUT') => '请提供不超过 32 KiB 的普通文本。',
          BridgeError(code: 'FILTER_TIMEOUT' || 'FILTER_UNAVAILABLE') =>
            '本机命令不可用或已超时，请检查系统工具。',
          BridgeError(code: 'AGENT_TASK_CHANGED') => '任务已更新，请重新打开。',
          BridgeError(code: 'STUDIO_SERVICE_PENDING' || 'STUDIO_JOB_BUSY') =>
            '已在后台处理，请回原会话查看。',
          BridgeError(code: 'AGENT_TASK_PENDING') => '上次结果待核对，未重复执行。',
          BridgeError(code: 'AGENT_TASK_LIMIT') => '当前会话版本已满，请新建会话。',
          BridgeError(code: 'AGENT_FOLDER_REQUIRED') => '请先打开授权的项目文件夹。',
          BridgeError(
            code: 'AGENT_PLAN_INVALID' ||
                'AGENT_TOOL_UNKNOWN' ||
                'STUDIO_INVALID',
          ) =>
            '未得到可执行计划。可改写需求或直接查找资料。',
          BridgeError(
            code: 'STUDIO_CHANGED' || 'STUDIO_LOCKED' || 'STUDIO_FILE_CHANGED',
          ) =>
            '来源已改变，请重新打开。',
          _ => providerError(e),
        };
      }
    } finally {
      if (t == ticket && live) setState(() => busy = false);
    }
  }

  Future<List<AssistantSource>> read(String kind, String query) =>
      queryStudioSources(
        handle: handle,
        scope: widget.scope,
        kind: kind,
        term: query,
      );
  Future<void> verify(List<AssistantSource> selected) async {
    await validate();
    for (final group in selected.map((s) => (s.kind, s.query)).toSet()) {
      final fresh = await read(group.$1, group.$2);
      if (!live ||
          selected
              .where((s) => s.kind == group.$1 && s.query == group.$2)
              .any((s) => !fresh.contains(s))) {
        throw const FormatException('引用已变化，请重新查找。');
      }
    }
    await validate();
  }

  Future<void> search(String kind) => perform(() async {
    final key = {'database', 'sales_review'}.contains(kind)
        ? ''
        : term.text.trim();
    if (key.isEmpty && (kind == 'history' || kind == 'files')) {
      throw const FormatException('请输入要查找的关键词。');
    }
    final rows = await read(kind, key);
    if (!live) return;
    hits
      ..clear()
      ..addAll(rows);
    if (rows.isEmpty) error = '没有匹配的内容，请换个关键词。';
  });

  Future<void> review(AssistantStage stage) => perform(() async {
    final report = stage.report;
    if (report == null || widget.reviewReport == null) return;
    await widget.reviewReport!(stage);
    if (!live) return;
    await journal.load();
    observations.remove(stage.step);
  });

  Future<void> revise(AssistantStage parent) => perform(() async {
    if (!original || parent.phase != 'verified') return;
    await journal.change(parent.slot, 'revise', proof: parent.report);
    if (!live) return;
    hits.clear();
    picks.clear();
    observations.clear();
    await executeStage(journal.stages.single);
  });

  Future<void> invoke(AssistantStage stage) =>
      perform(() => executeStage(stage));
  Future<void> executeStage(AssistantStage stage) async {
    final step = stage.step;
    if (!original ||
        observations.containsKey(step) ||
        !journal.stages.contains(stage)) {
      return;
    }
    if (step.tool == 'code') {
      if (!widget.code) return;
      final attempt = await journal.change(stage.slot, 'claim');
      if (mounted && live) Navigator.of(context).pop((codeAttempt: attempt));
      return;
    }
    if (step.tool == 'terminal') {
      final data = await inspect<FilterInput>(
        builder: (_) => AssistantFilter(goal: widget.goal),
      );
      if (!live || data == null) return;
      await validate();
      final token = await journal.change(stage.slot, 'claim');
      if (!live) return;
      String result;
      try {
        result = await runStudioTextFilter(
          handle: handle,
          scope: widget.scope,
          attempt: token,
          operation: data.operation,
          input: data.input,
        );
      } finally {
        if (live) await journal.load();
      }
      if (!live) return;
      await validate();
      if (journal.stages[stage.slot].phase != 'observed') {
        throw const FormatException('执行结果未确认。');
      }
      observations[step] = result;
      return;
    }
    final executor = widget.execute;
    if (executor == null) return;
    final frozen = List<AssistantSource>.of(picks);
    await verify(frozen);
    if (step.tool == 'write' && !journal.sameTarget) {
      throw const FormatException('请选回原模型，或用当前模型重新规划。');
    }
    final attempt = await journal.change(stage.slot, 'claim');
    if (!live) return;
    String? draft;
    if (step.tool == 'write') {
      draft = await widget.model.ask(
        '根据以下要求写一份文稿，只返回文稿正文，适合保存为 Word 或 PDF。\n${widget.goal}',
        live: () => live,
        check: validate,
      );
      await validate();
      if (draft.trim().isEmpty || utf8.encode(draft).length > 16384) {
        throw const FormatException('文稿为空或过长，请缩短需求。');
      }
    }
    if (!live) return;
    final result = await executor(step, draft, () => verify(frozen), attempt);
    if (!live) return;
    await validate();
    if ({'sales', 'web', 'document', 'browser'}.contains(step.tool)) {
      await journal.load();
      if (!live) return;
      if (journal.selected?.revision != attempt) {
        if (journal.stages[stage.slot].report == null) {
          throw const FormatException('任务已变化，请重新打开。');
        }
        final current = journal.stages[stage.slot];
        if (step.tool == 'sales' &&
            current.phase == 'verified' &&
            current.report == result.proof) {
          observations[step] = result.label;
        }
        return;
      }
    }
    if (step.tool == 'sales') {
      await journal.change(stage.slot, 'waiting');
    } else {
      await journal.change(
        stage.slot,
        result.proof != null
            ? 'observed'
            : step.tool == 'document' || result.notSent
            ? 'waiting'
            : 'unknown',
        proof: result.proof,
      );
    }
    observations[step] = result.label;
  }

  bool stopped = false;
  bool reading = false;
  Future<void> readRemaining() async {
    final pending = journal.stages
        .where(
          (s) =>
              s.step.permission == 'read' &&
              {'ready', 'waiting', 'started'}.contains(s.phase),
        )
        .toList();
    if (pending.isEmpty) return;
    setState(() {
      reading = true;
      stopped = false;
    });
    var failed = 0;
    try {
      for (final stage in pending) {
        if (!live || stopped) break;
        try {
          await sources(stage);
        } on BridgeError catch (e) {
          if (!{'STUDIO_FILE_SEARCH', 'STUDIO_FILE_CHANGED'}.contains(e.code)) {
            rethrow;
          }
          await validate();
          if (journal.stages[stage.slot].phase == 'started') {
            await journal.change(stage.slot, 'waiting');
          }
          failed++;
        }
      }
      if (!live) return;
      if (stopped) {
        error = '已停止查找，可从未完成的步骤继续。';
      } else if (failed > 0) {
        error = '有 $failed 步未完成。请核对文件后继续。';
      } else if (hits.isEmpty &&
          journal.stages.every((s) => s.step.permission == 'read')) {
        error = '没有找到可用的来源，请调整关键词。';
      }
    } finally {
      reading = false;
    }
  }

  Future<void> sources(AssistantStage stage) async {
    final s = stage.step;
    final first = stage.phase != 'observed';
    if (first) await journal.change(stage.slot, 'claim');
    if (!live) return;
    var rows = await read(s.tool, s.query);
    if (!live || reading && stopped) return;
    final retry = retryLiteral(s.tool, s.query, widget.goal);
    if (rows.isEmpty && retry != null) {
      await validate();
      rows = await read(s.tool, retry);
    }
    if (!live || reading && stopped) return;
    await validate();
    final digest = AssistantJournal.digest(
      rows.map((r) => r.digest).toList()..sort(),
    );
    if (first) {
      await journal.change(stage.slot, 'read', proof: digest);
    } else if (digest != stage.proof) {
      error = '来源已变化，当前显示最新资料。';
      picks.clear();
      hits.clear();
    }
    if (!live) return;
    for (final row in rows) {
      if (hits.length < 24 && !hits.any((s) => s.digest == row.digest)) {
        hits.add(row);
      }
    }
    if (!first && rows.isEmpty) error = '当前没有可用的资料。';
  }

  String action(AssistantStep step) => switch (step.tool) {
    'web' when step.query.isNotEmpty => '搜索「${step.query}」',
    'document' => '选择并阅读文档',
    'write' => '生成文稿并打开编辑器',
    'sales' => '选择销售文件并汇总',
    _ => step.title,
  };
  Future<void> propose() => perform(() async {
    final goal = question.text.trim();
    if (goal.isEmpty || utf8.encode(goal).length > 1800) {
      throw const FormatException('请输入简短的任务目标。');
    }
    final catalog = await studioAssistantTools(
      handle: handle,
      scope: widget.scope,
    );
    if (!live) return;
    final prompt = planningMessage(
      goal,
      permitted: catalog.map((step) => step.tool).toSet(),
      folder: widget.hasFolder,
      desktop: widget.desktop,
      code: widget.code,
    );

    if (journal.selected?.phase == 'planning' &&
        journal.selected?.objective == widget.goal) {
      final yes = await inspect<bool>(
        builder: (ctx) => AlertDialog(
          title: const Text('重新请求计划？'),
          content: const Text('上次请求未收到完整结果，重新请求可能再次计费。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('新建计划'),
            ),
          ],
        ),
      );
      if (!live || yes != true) return;
    }
    observations.clear();
    hits.clear();
    picks.clear();
    await journal.start();
    if (!live) return;
    final result = await widget.model.ask(
      prompt,
      live: () => live,
      check: validate,
    );
    await validate();
    await journal.adopt(result);
    if (!live) return;
    await readRemaining();
    if (!live || !widget.planOnOpen || stopped || error != null || !original) {
      return;
    }
    // The next surface is local. No arbitrary path, destination, model
    // invocation, shell input or write is approved by a plan.
    final remaining = journal.stages
        .where((s) => s.phase != 'observed')
        .toList();
    if (remaining.length == 1 &&
        {'sales', 'terminal', 'mcp'}.contains(remaining.single.step.tool)) {
      await executeStage(remaining.single);
    }
  });

  Widget stageView(AssistantStage stage) {
    final s = stage.step;
    final note = observations[s];
    final done = stage.phase == 'observed';
    final paused = stage.phase == 'started' || stage.phase == 'waiting';
    final canSelect = {
      'sales',
      'document',
      'code',
      'terminal',
      'web',
      'browser',
    }.contains(s.tool);
    if (stage.report != null && s.tool == 'code') {
      final label = switch (stage.phase) {
        'proposed' => '查看修复差异',
        'applied' => '查看已应用的修复',
        'unknown' => '核对工程原件',
        'tests_failed' => '测试未通过',
        'compile_failed' => '编译未通过',
        'passed' => '工程测试通过',
        'reverted' => '修复已回滚',
        'superseded' => '工程已有新记录',
        'unresolved' => '工程仍有问题',
        _ => '查看工程检查记录',
      };
      if (!{'proposed', 'applied', 'unknown'}.contains(stage.phase)) {
        return Text(label);
      }
      return TextButton(
        onPressed: busy || widget.reviewReport == null
            ? null
            : () => review(stage),
        child: Text(label),
      );
    }
    if (stage.report != null && s.tool != 'sales') {
      return TextButton.icon(
        icon: const Icon(Icons.description_outlined),
        onPressed: busy || widget.reviewReport == null
            ? null
            : () => review(stage),
        label: Text(stage.phase == 'verified' ? '查看调研报告' : '核对原调研报告'),
      );
    }
    if (stage.report != null) {
      final verified = stage.phase == 'verified';
      return Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text(
            verified ? note ?? '销售报告已保存并核验' : '结果待确认，请查询原记录',
            key: const ValueKey('observation-sales'),
          ),
          TextButton(
            key: const ValueKey('review-sales'),
            onPressed: busy || widget.reviewReport == null
                ? null
                : () => review(stage),
            child: Text(verified ? '查看交付' : '核对原文件'),
          ),
          if (verified &&
              widget.desktop &&
              original &&
              !journal.versions.any(
                (v) => v.stages.any(
                  (s) =>
                      s.step.tool == 'sales' &&
                      s.proof == stage.report &&
                      s.phase != 'verified',
                ),
              ))
            TextButton(
              key: const ValueKey('revise-sales'),
              onPressed: busy ? null : () => revise(stage),
              child: const Text('补充或替换表格'),
            ),
        ],
      );
    }
    if (note != null && s.tool == 'terminal') {
      return SelectableText(note, key: const ValueKey('filter-result'));
    }
    if (note != null) {
      return Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text('${s.title} · $note', key: ValueKey('observation-${s.tool}')),
          if (stage.phase == 'waiting' && canSelect && original)
            TextButton(
              key: ValueKey('resume-${s.tool}'),
              onPressed: busy
                  ? null
                  : () {
                      observations.remove(s);
                      unawaited(invoke(stage));
                    },
              child: Text(
                {'sales', 'document'}.contains(s.tool) ? '继续选择文件' : '继续',
              ),
            ),
        ],
      );
    }
    if (s.permission == 'read') {
      return TextButton.icon(
        icon: const Icon(Icons.source_outlined),
        onPressed: busy || !original
            ? null
            : () => perform(() => sources(stage)),
        label: Text(
          [
            if (done) '查看来源',
            s.title,
            if (s.query.isNotEmpty) s.query,
          ].join(' · '),
        ),
      );
    }
    if (done) return Text('${s.title} · 已完成');
    if (stage.phase == 'unknown' || paused && !canSelect) {
      return Text('${s.title} · 请核对原记录');
    }
    final allowed = switch (s.tool) {
      'sales' || 'write' => widget.desktop,
      'code' => widget.code,
      _ => true,
    };
    return OutlinedButton.icon(
      key: ValueKey('execute-${s.tool}'),
      icon: const Icon(Icons.arrow_forward_rounded),
      onPressed: busy || !original || !allowed ? null : () => invoke(stage),
      label: Text(
        s.tool == 'sales' && stage.proof != null
            ? '选择原表和新增表'
            : paused && s.tool == 'code'
            ? '继续工程检查'
            : paused && {'document', 'sales'}.contains(s.tool)
            ? '重新选择文件继续'
            : action(s),
      ),
    );
  }

  Future<void> ask() => perform(() async {
    final selected = List<AssistantSource>.of(picks);
    if (question.text.trim().isEmpty) {
      throw const FormatException('请说明想从资料中了解什么。');
    }
    if (widget.model.remote && selected.any((s) => s.localOnly)) {
      throw const FormatException(ModelNeed.privateNotice);
    }
    final prompt = sourcePrompt(question.text.trim(), selected);
    if (utf8.encode(prompt).length > 3000) {
      throw const FormatException('选段较长，请减少引用。');
    }
    await verify(selected);
    if (widget.model.remote) {
      if (!mounted || !live) return;
      final yes = await inspect<bool>(
        builder: (ctx) => AlertDialog(
          title: Text('发送选段到 ${widget.model.title}？'),
          content: SizedBox(
            width: 460,
            child: SingleChildScrollView(child: SelectableText(prompt)),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('发送本次选段'),
            ),
          ],
        ),
      );
      if (yes != true || !live) return;
    }
    final result = await widget.model.ask(
      prompt,
      live: () => live,
      check: () => verify(selected),
    );
    await verify(selected);
    if (!validCitations(result, selected.length)) {
      throw const FormatException('回答缺少有效出处，请查阅原文。');
    }
    answer = result;
  });

  @override
  Widget build(BuildContext context) {
    final remote = widget.model.remote;
    final available = widget.model.available;
    final readonly =
        widget.quote != null ||
        widget.scope.sessionId == null ||
        widget.goal.trim().isEmpty;
    return AlertDialog(
      scrollable: true,
      title: const Text('项目助手'),
      content: SizedBox(
        width: 560,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: question,
              enabled: !busy,
              minLines: 1,
              maxLines: 4,
              maxLength: 1800,
              decoration: const InputDecoration(
                labelText: '希望完成什么？',
                counterText: '',
              ),
              onChanged: (_) => setState(() {
                answer = null;
              }),
            ),
            const SizedBox(height: 8),
            if (!loading &&
                !available &&
                widget.planOnOpen &&
                journal.selected?.objective != widget.goal)
              const Text('先在会话中选择模型即可自动规划。下方仍可直接查找本机资料。'),
            if (!loading && available && !readonly) ...[
              FilledButton.icon(
                key: const ValueKey('assistant-plan'),
                icon: const Icon(Icons.auto_awesome),
                onPressed:
                    busy ||
                        question.text != widget.goal ||
                        remote && ModelNeed.requiresLocal(question.text)
                    ? null
                    : propose,
                label: Text(
                  journal.selected?.objective == widget.goal
                      ? '重新规划'
                      : '规划并查找资料',
                ),
              ),
              Text(
                question.text != widget.goal
                    ? '规划使用原会话中的需求。'
                    : '${widget.model.title} · ${remote ? "仅发送需求" : "本机处理"}${widget.model.provider == null ? "" : "，服务商可能收费"}',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
            if (busy || loading)
              if (widget.command == null)
                const LinearProgressIndicator()
              else
                const Text('正在处理…'),
            if (error != null)
              Text(
                error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),

            if (journal.selected case final run?) ...[
              if (journal.versions.length > 1)
                DropdownButton<AssistantRun>(
                  isExpanded: true,
                  value: run,
                  items: [
                    for (final r in journal.versions)
                      DropdownMenuItem(
                        value: r,
                        child: Text(
                          '第 ${r.version} 版 · ${r.objective}',
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                  onChanged: busy
                      ? null
                      : (value) => setState(() {
                          journal.selected = value;
                          hits.clear();
                          picks.clear();
                          observations.clear();
                          answer = null;
                          error = null;
                        }),
                ),
              if (run.objective != widget.goal) ...[
                SelectableText('原任务 · ${run.objective}'),
                if (widget.goal.isEmpty)
                  TextButton.icon(
                    key: const ValueKey('resume-assistant-task'),
                    icon: const Icon(Icons.restore),
                    label: const Text('恢复到原会话继续'),
                    onPressed: busy
                        ? null
                        : () => Navigator.of(context).pop(run),
                  )
                else
                  const Text('草稿已有内容，清空后可恢复原任务。'),
              ],
              if (!busy && run.phase == 'planning') const Text('上次规划未收到结果。'),
              if (!busy && run.phase == 'invalid') const Text('上次计划无效，请调整需求。'),
              if (reading)
                TextButton(
                  onPressed: stopped
                      ? null
                      : () => setState(() => stopped = true),
                  child: const Text('停止查找'),
                )
              else if (original &&
                  run.stages.any(
                    (s) => s.step.permission == 'read' && s.phase != 'observed',
                  ))
                TextButton.icon(
                  key: const ValueKey('resume-reads'),
                  onPressed: busy ? null : () => perform(readRemaining),
                  icon: const Icon(Icons.play_arrow),
                  label: const Text('继续未完成的查找'),
                ),
              for (final stage in run.stages) stageView(stage),
            ],
            const Divider(height: 24),
            TextField(
              key: const ValueKey('assistant-term'),
              controller: term,
              enabled: !busy,
              decoration: const InputDecoration(
                prefixIcon: Icon(Icons.search),
                hintText: '输入关键词，查找项目资料',
              ),
              onSubmitted: (_) => search('history'),
            ),
            Wrap(
              children: [
                for (final (kind, title) in [
                  ('history', '历史回答'),
                  ('results', '已交付成果'),
                  if (widget.hasFolder) ('files', '项目文件'),
                  ('database', '项目统计'),
                  if (widget.scope.sessionId != null) ('sales_review', '月报差额'),
                ])
                  TextButton(
                    key: ValueKey('search-$kind'),
                    onPressed: busy ? null : () => search(kind),
                    child: Text(title),
                  ),
              ],
            ),
            if (widget.memory case final panel?)
              TextButton.icon(
                key: const ValueKey('assistant-memory'),
                onPressed: busy
                    ? null
                    : () => perform(() async {
                        await inspect<void>(builder: panel);
                        if (live) await validate();
                      }),
                icon: const Icon(Icons.bookmark_outline),
                label: const Text('核对项目记忆'),
              ),
            for (final item in {...picks, ...hits})
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                value: picks.contains(item),
                title: Text(
                  '${picks.contains(item) ? "[${picks.indexOf(item) + 1}] " : ""}${item.title}',
                ),
                subtitle: Text(
                  item.body,
                  maxLines: 4,
                  overflow: TextOverflow.ellipsis,
                ),
                secondary: IconButton(
                  tooltip: '查看原文摘录',
                  icon: const Icon(Icons.article_outlined),
                  onPressed: busy
                      ? null
                      : () => inspect<void>(
                          builder: (ctx) => AlertDialog(
                            title: Text(item.title),
                            scrollable: true,
                            content: SelectableText(item.body),
                            actions: [
                              TextButton(
                                onPressed: () => Navigator.pop(ctx),
                                child: const Text('关闭'),
                              ),
                            ],
                          ),
                        ),
                ),
                onChanged: busy || !picks.contains(item) && picks.length >= 4
                    ? null
                    : (value) => setState(() {
                        answer = null;
                        if (value == true) {
                          picks.add(item);
                        } else {
                          picks.remove(item);
                        }
                      }),
              ),
            if (picks.isNotEmpty && available)
              FilledButton(
                onPressed: busy ? null : ask,
                child: Text(
                  remote
                      ? '预览并引用 ${picks.length} 条资料'
                      : '引用 ${picks.length} 条资料回答',
                ),
              ),
            if (answer != null) StudioMarkdown(answer!),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(busy ? '停止等待' : '关闭'),
        ),
      ],
    );
  }
}
