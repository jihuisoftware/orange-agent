import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import 'assistant_model.dart';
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
    this.quote,
  });
  final AssistantModel model;
  final StudioToolScope scope;
  final String goal;
  final AssistantSource? quote;
  final bool Function() current;
  final bool hasFolder, desktop, code;
  final Future<String> Function(
    AssistantStep,
    String?,
    Future<void> Function(),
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
  List<AssistantStep> steps = const [];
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
    if (!live || busy) return;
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
    final key = kind == 'database' ? '' : term.text.trim();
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

  Future<void> invoke(AssistantStep step) => perform(() async {
    if (!steps.contains(step) ||
        observations.containsKey(step) ||
        question.text != widget.goal) {
      return;
    }
    if (step.tool == 'code') {
      if (mounted && live) Navigator.of(context).pop(step);
      return;
    }
    final executor = widget.execute;
    if (executor == null) return;
    final frozen = List<AssistantSource>.of(picks);
    await verify(frozen);
    String? draft;
    if (step.tool == 'write') {
      // Do not silently include any excerpts, memory or tool results.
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
    observations[step] = '等待确认结果';
    final result = await executor(step, draft, () => verify(frozen));
    if (!live) return;
    await validate();
    observations[step] = result;
  });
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
    final prompt = planningMessage(
      goal,
      folder: widget.hasFolder,
      desktop: widget.desktop,
      code: widget.code,
    );
    steps = [];
    hits.clear();
    picks.clear();
    final result = await widget.model.ask(
      prompt,
      live: () => live,
      check: validate,
    );
    await validate();
    final plan = await planStudioActions(
      handle: handle,
      scope: widget.scope,
      proposal: result,
    );
    if (!live) return;
    if (plan.any(
      (step) => switch (step.tool) {
        'sales' || 'write' => !widget.desktop,
        'code' => !widget.code,
        'files' => !widget.hasFolder,
        _ => false,
      },
    )) {
      throw const FormatException('当前项目无法使用所选工具，请调整需求。');
    }
    steps = plan;
    for (final step in steps.where((s) => s.permission == 'read')) {
      if (!live) return;
      final rows = await read(step.tool, step.query);
      if (!live) return;
      for (final row in rows) {
        if (hits.length < 24 && !hits.any((s) => s.digest == row.digest)) {
          hits.add(row);
        }
      }
    }
    if (steps.every((s) => s.permission == 'read') && hits.isEmpty) {
      error = '未找到证据，可以调整关键词。';
    }
  });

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
                steps = [];
                answer = null;
              }),
            ),
            const SizedBox(height: 8),
            if (available && !readonly) ...[
              FilledButton.icon(
                key: const ValueKey('assistant-plan'),
                icon: const Icon(Icons.auto_awesome),
                onPressed:
                    busy ||
                        question.text != widget.goal ||
                        remote && ModelNeed.requiresLocal(question.text)
                    ? null
                    : propose,
                label: const Text('规划并查找资料'),
              ),
              Text(
                question.text != widget.goal
                    ? '规划使用原会话中的需求。'
                    : '${widget.model.title} · 只用本次需求制定计划，资料留在本机。${widget.model.provider == null ? "" : "模型调用可能计费。"}',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
            if (busy) const LinearProgressIndicator(),
            if (error != null)
              Text(
                error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            for (final step in steps)
              if (step.permission == 'read')
                Text(
                  '${step.title} ${step.query}',
                  style: Theme.of(context).textTheme.bodySmall,
                )
              else if (observations[step] case final result?)
                Text(
                  '${step.title} · $result',
                  key: ValueKey('observation-${step.tool}'),
                )
              else
                OutlinedButton.icon(
                  key: ValueKey('execute-${step.tool}'),
                  icon: const Icon(Icons.arrow_forward_rounded),
                  onPressed: busy || readonly || question.text != widget.goal
                      ? null
                      : () => invoke(step),
                  label: Text(action(step)),
                ),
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
                ])
                  TextButton(
                    key: ValueKey('search-$kind'),
                    onPressed: busy ? null : () => search(kind),
                    child: Text(title),
                  ),
              ],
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
