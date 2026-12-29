import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import 'chat_gateway.dart';
import 'chat_reference.dart';
import 'goal_memory_panel.dart';
import 'history_digest.dart';
import 'memory_purpose.dart';
import 'project_finder.dart';
import 'project_recall.dart';
import 'src/rust/api/memory.dart' show MemorySelection;
import 'src/rust/api/studio.dart';
import 'studio_markdown.dart';
import 'studio_budget.dart';
import 'studio_search.dart';
import 'src/rust/api/host.dart' show HostWorkspaceRef;

/// Only committed turns from this exact project and revision are eligible.
class ProjectExcerpt {
  const ProjectExcerpt(this.head, this.body, this.coverage);
  final SessionHead head;
  final String body;
  final String coverage;

  static ({String value, String range}) _clip(String text, int limit) {
    final out = StringBuffer();
    var size = 0;
    final trimmed = text.trim();
    final start = utf8
        .encode(text.substring(0, text.length - text.trimLeft().length))
        .length;
    final total = utf8.encode(text).length;
    for (final rune in trimmed.runes) {
      final n = rune < 128
          ? 1
          : rune < 2048
          ? 2
          : rune < 65536
          ? 3
          : 4;
      if (size + n > limit) {
        out.write('…');
        break;
      }
      out.writeCharCode(rune);
      size += n;
    }
    return (value: out.toString(), range: '[$start, ${start + size}) / $total');
  }

  static ProjectExcerpt? from(
    String project,
    SessionHead expected,
    StudioSession session,
  ) {
    if (expected.projectId != project ||
        session.head != expected ||
        expected.archived ||
        expected.unconfirmed ||
        expected.turnCount == 0 ||
        expected.turnCount != session.turns.length) {
      return null;
    }
    final turn = session.turns.last;
    final q = _clip(turn.question, 156);
    final a = _clip(turn.answer, 420);
    return ProjectExcerpt(
      expected,
      '问：${q.value}\n答：${a.value}',
      '取用字节范围 · 问 ${q.range} · 答 ${a.range}',
    );
  }
}

class StudioSources extends StatefulWidget {
  const StudioSources({
    super.key,
    required this.gateway,
    required this.project,
    required this.isCurrent,
    required this.localIdentity,
    this.localContextTokens,
    required this.protocol,
    this.activeSession,
    this.scope,
    this.memory,
    this.memoryAccess,
    this.tool,
    this.knowledge,
    this.knowledgeAccess,
  });
  final ChatGateway gateway;
  final HostWorkspaceRef? scope;
  final StudioProject project;
  final bool Function() isCurrent;
  final String? localIdentity;
  final int? localContextTokens;
  final String protocol;
  final String? activeSession;
  final ChatReference? Function()? memory, knowledge;
  final MemorySelection? Function()? memoryAccess;
  final KnowledgeScope? Function()? knowledgeAccess;
  final ChatReference? tool;

  @override
  State<StudioSources> createState() => _StudioSourcesState();
}

class _StudioSourcesState extends State<StudioSources>
    with WidgetsBindingObserver {
  final question = TextEditingController(
    text: '根据所选资料，归纳项目进展、已确认的决定和待办。标注来源编号，不确定的内容请说明。',
  );
  List<SourceItem> items = [];
  final digestRows = <int>{};
  int sessionCount = 0;
  final selected = <int>{};
  bool selectedOnly = false;
  String? answer, notice, request, reviewedInput;
  bool loading = true, asking = false;
  int epoch = 0;
  Timer? monitor;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(load());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    invalidate();
    question.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed && mounted) {
      clear('已清除临时资料，返回后可重新读取。');
      question.clear();
    }
  }

  Future<void> cancel(String id) async {
    try {
      await widget.gateway.cancelLocal(id);
    } catch (_) {
      if (mounted && request == null && !asking) {
        setState(() => notice = '已清空本次展示，尚未确认模型停止。');
      }
    }
  }

  void invalidate() {
    epoch++;
    monitor?.cancel();
    final id = request;
    request = null;
    if (id != null) unawaited(cancel(id));
    selected.clear();
    digestRows.clear();
    sessionCount = 0;
    selectedOnly = false;
    reviewedInput = null;
    answer = null;
    items = [];
    asking = false;
    loading = false;
  }

  void clear(String reason) {
    if (!mounted) return;
    setState(() {
      invalidate();
      notice = reason;
    });
  }

  bool live(int n) => mounted && n == epoch;
  String get handle => widget.gateway.handle;
  Future<bool> validate(int n, Iterable<SourceItem> sources) async {
    if (!live(n) || !widget.isCurrent()) return false;
    try {
      final projects = await studioProjects(handle: handle);
      if (!live(n) || !projects.contains(widget.project)) return false;
      return await SourceItem.validate(
        sources,
        () => live(n) && widget.isCurrent(),
      );
    } catch (_) {
      return false;
    }
  }

  void watch(int n) {
    monitor?.cancel();
    monitor = Timer(const Duration(seconds: 2), () async {
      if (!live(n)) return;
      // Recheck selected turns too. A preview may outlive a session edit.
      final valid = await validate(n, [
        for (final (i, item) in items.indexed)
          if (item.head == null ||
              selected.contains(i) ||
              digestRows.contains(i))
            item,
      ]);
      if (!live(n)) return;
      if (!valid) {
        clear('来源、项目或授权已变化，请重新读取。');
        return;
      }
      watch(n);
    });
  }

  Future<SourceItem> sessionSource(SessionHead row, bool digest) async {
    final project = widget.project.id;
    final session = await openStudioSession(handle: handle, id: row.id);
    if (digest) {
      final quote = HistoryDigest.from(project, row, session);
      if (quote == null) throw const FormatException();
      final skipped = row.turnCount - quote.ordinals.length;
      return SourceItem(
        ChatReference('${row.title} · 历史摘要与待办', quote.body, () async {
          final now = await openStudioSession(handle: handle, id: row.id);
          return HistoryDigest.from(project, row, now)?.body == quote.body;
        }),
        head: row,
        coverage: [
          '摘录第 ${quote.ordinals.join("、")} 轮，略过 $skipped 轮',
          '待核对 ${quote.pending} 条',
          if (quote.omitted > 0) '另有 ${quote.omitted} 条待办未列出',
        ].join(' · '),
      );
    }
    final excerpt = ProjectExcerpt.from(project, row, session);
    if (excerpt == null) throw const FormatException();
    return SourceItem(
      ChatReference(
        '${row.title} · 第 ${row.turnCount} 轮',
        excerpt.body,
        () async {
          final now = await openStudioSession(handle: handle, id: row.id);
          return ProjectExcerpt.from(project, row, now)?.body == excerpt.body;
        },
      ),
      head: row,
      coverage: excerpt.coverage,
    );
  }

  Future<void> toggleDigest(int index) async {
    if (asking || loading || !widget.isCurrent() || index >= sessionCount) {
      return;
    }
    final n = epoch;
    final digest = !digestRows.contains(index);
    final head = items[index].head!;
    setState(() {
      loading = true;
      selected.remove(index);
      selectedOnly = false;
      reviewedInput = answer = notice = null;
    });
    try {
      final next = await sessionSource(head, digest);
      if (!await validate(n, [next])) throw const FormatException();
      if (!live(n)) return;
      setState(() {
        items[index] = next;
        if (digest) {
          digestRows.add(index);
        } else {
          digestRows.remove(index);
        }
        loading = false;
      });
      watch(n);
    } catch (_) {
      if (live(n)) clear('会话或资料权限已变化，请重新读取。');
    }
  }

  Future<void> load() async {
    invalidate();
    final n = epoch;
    setState(() {
      loading = true;
      notice = null;
    });
    try {
      final project = widget.project.id;
      final rows = await studioSessions(
        handle: handle,
        projectId: project,
        query: '',
        archived: false,
      );
      final available = <SourceItem>[];
      final digests = <int>{};
      final eligible = rows.where(
        (r) => r.turnCount > 0 && !r.unconfirmed && !r.archived,
      );
      final ordered = [
        ...eligible.where((r) => r.id == widget.activeSession),
        ...eligible.where((r) => r.id != widget.activeSession),
      ];
      for (final row in ordered.take(8)) {
        if (!live(n)) return;
        final digest =
            widget.tool == null &&
            row.id == widget.activeSession &&
            row.turnCount > 1;
        if (digest) digests.add(available.length);
        available.add(await sessionSource(row, digest));
      }
      if (widget.tool case final ref?) {
        if (utf8.encode(ref.text).length > 2000 ||
            ref.text.trim().isEmpty ||
            !await validate(n, [SourceItem(ref)])) {
          if (live(n)) clear('工具结果或授权已失效，请重新核对。');
          return;
        }
        available.insert(0, SourceItem(ref));
      }
      if (!await validate(n, [for (final i in digests) available[i]])) {
        if (live(n)) clear('当前项目已变化，请关闭后重新打开。');
        return;
      }
      if (!live(n)) return;
      setState(() {
        items = available;
        sessionCount = widget.tool == null ? available.length : 0;
        digestRows.addAll(digests);
        if (widget.tool != null) selected.add(0);
        loading = false;
      });
      watch(n);
    } catch (_) {
      if (live(n)) clear('无法读取当前项目。请检查目录授权或刷新会话。');
    }
  }

  Future<void> search(HostWorkspaceRef scope) async {
    final n = epoch;
    if (!widget.isCurrent() ||
        widget.project.workspaceId != scope.workspaceId) {
      return;
    }
    final source = await showDialog<ChatReference>(
      context: context,
      builder: (_) => StudioSearchDialog(
        handle: handle,
        projectId: widget.project.id,
        scope: scope,
        authorized: () => live(n) && widget.isCurrent(),
      ),
    );
    if (source != null && live(n) && widget.isCurrent()) await attach(source);
  }

  Future<void> findSources() async {
    if (asking || loading || !widget.isCurrent() || widget.tool != null) return;
    final n = epoch;
    final chosen = await showDialog<List<SourceItem>>(
      context: context,
      builder: (_) => ProjectFinder(
        handle: handle,
        project: widget.project,
        current: () => live(n) && widget.isCurrent(),
        scope: widget.scope,
        memoryAccess: widget.memoryAccess,
        knowledgeAccess: widget.knowledgeAccess,
      ),
    );
    if (chosen == null || chosen.isEmpty || !live(n) || !widget.isCurrent()) {
      return;
    }
    await attachSources(chosen, focusSelection: true);
  }

  Future<void> attach(ChatReference? ref) async {
    if (asking || loading) return;
    if (ref == null) {
      setState(() => notice = '请先打开个人记忆或在知识库中打开一条引用。');
      return;
    }
    await attachSources([SourceItem(ref)]);
  }

  Future<void> attachSources(
    List<SourceItem> additions, {
    bool focusSelection = false,
  }) async {
    if (asking || loading || !widget.isCurrent()) return;
    if (additions.any(
      (s) => s.ref.text.trim().isEmpty || utf8.encode(s.ref.text).length > 2000,
    )) {
      setState(() => notice = '资料超过 2000 字节，请在来源页选取更短片段。');
      return;
    }
    final n = epoch;
    setState(() => loading = true);
    if (!await validate(n, additions)) {
      if (live(n)) clear('资料已变化或不可用，请返回来源页核对。');
      return;
    }
    if (!live(n)) return;
    setState(() {
      loading = false;
      notice = null;
      for (final source in additions) {
        final ref = source.ref;
        final previous = items.indexWhere(
          (s) =>
              s.head == source.head &&
              s.ref.binding == ref.binding &&
              s.ref.title == ref.title &&
              s.ref.text == ref.text,
        );
        if (previous < 0) {
          items.add(source);
        } else {
          items[previous] = source;
        }
        if (chooseMemorySource(
          selected,
          previous < 0 ? items.length - 1 : previous,
          (index) => items[index].ref.memoryPurpose,
        )) {
          notice = '本次摘要已改用刚选择的同主题记忆。';
        }
      }
      if (focusSelection) selectedOnly = true;
      answer = null;
      reviewedInput = null;
    });
    watch(n);
  }

  String get references => (selected.toList()..sort())
      .map((i) => '[${i + 1}] ${items[i].ref.text}')
      .join('\n\n');

  ChatInput input() => ChatInput.compose(
    widget.localIdentity ?? '',
    const [],
    question.text,
    remote: false,
    includeHistory: false,
    localReference: references,
  );
  int get inputLimit => StudioBudget.input(widget.localContextTokens, 256);
  bool get promptTooLong {
    if (selected.isEmpty || question.text.trim().isEmpty) return false;
    try {
      return utf8.encode(input().wire).length > inputLimit;
    } on FormatException {
      return true;
    }
  }

  Future<void> previewSummary() async {
    if (loading ||
        asking ||
        memoryOverBudget ||
        promptTooLong ||
        selected.isEmpty ||
        question.text.trim().isEmpty) {
      return;
    }
    if (reviewedInput != null) {
      setState(() => reviewedInput = null);
      return;
    }
    final n = epoch;
    final payload = input().wire;
    final sources = [for (final i in selected) items[i]];
    setState(() => loading = true);
    if (!await validate(n, sources)) {
      if (live(n)) clear('来源、项目或授权已变化，请重新读取。');
      return;
    }
    if (!live(n)) return;
    setState(() {
      loading = false;
      reviewedInput = payload;
    });
  }

  bool get memoryOverBudget {
    final linked = selected
        .map((i) => items[i].ref)
        .where((r) => r.binding != null);
    return linked.length > 5 ||
        linked.fold<int>(0, (n, r) => n + utf8.encode(r.text).length) > 1200;
  }

  Future<void> summarize() async {
    final identity = widget.localIdentity;
    if (loading ||
        asking ||
        selected.isEmpty ||
        identity == null ||
        memoryOverBudget) {
      return;
    }
    final n = epoch;
    final sources = [for (final i in selected) items[i]];
    setState(() {
      asking = true;
      notice = null;
      answer = null;
    });
    try {
      final prompt = input();
      if (reviewedInput != null && prompt.wire != reviewedInput) {
        clear('资料已变化，请重新核对。');
        return;
      }
      final model = await widget.gateway.localModel();
      if (!live(n)) return;
      if (utf8.encode(prompt.wire).length >
          StudioBudget.input(model.contextTokens, 256)) {
        throw const FormatException('当前模型容量不足，请精简问题或取消部分选择。');
      }
      if (model.modelId != identity || !await validate(n, sources)) {
        if (live(n)) clear('模型、来源或权限已变化。');
        return;
      }
      if (!live(n)) return;
      final id = await widget.gateway.prepareLocal();
      if (!live(n)) {
        await cancel(id);
        return;
      }
      request = id;
      if (!await validate(n, sources)) {
        if (live(n)) clear('来源或授权已变化，本次未发送。');
        return;
      }
      final result = await widget.gateway.localRouted(
        id,
        identity,
        prompt,
        widget.protocol,
        256,
      );
      if (!live(n)) return;
      request = null;
      if (result.requestId != id ||
          result.route.location != 'managed' ||
          result.route.identity != identity ||
          result.route.model != model.displayName ||
          result.route.protocol != widget.protocol ||
          result.outputLimit != 256 ||
          !await validate(n, sources)) {
        if (live(n)) clear('无法确认回复来源，已清除临时内容。');
        return;
      }
      if (live(n)) setState(() => answer = result.text);
    } on FormatException catch (e) {
      if (live(n)) setState(() => notice = e.message);
    } catch (_) {
      if (live(n)) clear('未取得完整回答，请核对模型和资料后再试。');
    } finally {
      if (live(n)) {
        setState(() {
          request = null;
          asking = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final busy = loading || asking;
    final local = widget.localIdentity != null;
    final tooLong = local && promptTooLong;
    return AlertDialog(
      title: Text('${widget.project.title} · 项目摘要'),
      content: SizedBox(
        width: 620,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (widget.tool == null)
                FilledButton.tonalIcon(
                  key: const ValueKey('project-find'),
                  onPressed: busy ? null : findSources,
                  icon: const Icon(Icons.search),
                  label: const Text('查找会话、记忆和知识库'),
                ),
              if (widget.gateway.codexPreview &&
                  widget.memoryAccess != null &&
                  widget.tool == null)
                OutlinedButton.icon(
                  key: const ValueKey('project-recall'),
                  onPressed: busy
                      ? null
                      : () {
                          if (!widget.isCurrent()) return;
                          showDialog<void>(
                            context: context,
                            builder: (_) => ProjectRecallDialog(
                              gateway: widget.gateway,
                              project: widget.project,
                              current: () => mounted && widget.isCurrent(),
                              access: widget.memoryAccess!,
                              model: widget.localIdentity,
                              protocol: widget.protocol,
                            ),
                          );
                        },
                  icon: const Icon(Icons.manage_search),
                  label: const Text('询问项目记忆'),
                ),
              const Text('按置顶和最近更新列出最多 8 条会话的末轮摘录。草稿、未确认和归档会话不参与。'),
              if (selected.isNotEmpty)
                Wrap(
                  spacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    FilterChip(
                      selected: selectedOnly,
                      label: Text('只看已选（${selected.length}）'),
                      onSelected: busy
                          ? null
                          : (v) => setState(() => selectedOnly = v),
                    ),
                    TextButton(
                      onPressed: busy
                          ? null
                          : () => setState(() {
                              selected.clear();
                              reviewedInput = null;
                              selectedOnly = false;
                              answer = null;
                              notice = null;
                            }),
                      child: const Text('取消全选'),
                    ),
                  ],
                ),
              if (loading) const LinearProgressIndicator(),
              if (items.isEmpty && !loading) const Text('还没有可用的会话摘录。'),
              for (final (i, source) in items.indexed.where(
                (row) => !selectedOnly || selected.contains(row.$1),
              ))
                Card(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      CheckboxListTile(
                        key: ValueKey('source-pick-$i'),
                        title: Text('[${i + 1}] ${source.ref.title}'),
                        value: selected.contains(i),
                        onChanged: busy
                            ? null
                            : (on) => setState(() {
                                notice = null;
                                if (on == true) {
                                  if (chooseMemorySource(
                                    selected,
                                    i,
                                    (index) => items[index].ref.memoryPurpose,
                                  )) {
                                    notice = '本次摘要已改用刚选择的同主题记忆。';
                                  }
                                } else {
                                  selected.remove(i);
                                  if (selected.isEmpty) selectedOnly = false;
                                }
                                answer = null;
                                reviewedInput = null;
                              }),
                      ),
                      Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 8,
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            if (source.coverage case final coverage?)
                              Text(coverage, style: theme.textTheme.bodySmall),
                            SelectableText(source.ref.text),
                          ],
                        ),
                      ),
                      if (i < sessionCount && source.head!.turnCount > 1)
                        Wrap(
                          alignment: WrapAlignment.end,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            if (digestRows.contains(i))
                              const Text('本机按标记摘录，待办请对照原文核实。'),
                            TextButton(
                              key: ValueKey('history-digest-$i'),
                              onPressed: busy ? null : () => toggleDigest(i),
                              child: Text(
                                digestRows.contains(i) ? '只看最后一轮' : '查看历史摘要与待办',
                              ),
                            ),
                          ],
                        ),
                      if (source.head case final head? when widget.tool == null)
                        Align(
                          alignment: Alignment.centerRight,
                          child: TextButton(
                            onPressed: busy
                                ? null
                                : () => Navigator.pop(context, head.id),
                            child: const Text('打开来源会话'),
                          ),
                        ),
                    ],
                  ),
                ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                runSpacing: 4,
                children: [
                  if (widget.scope case final scope?)
                    OutlinedButton.icon(
                      key: const ValueKey('sources-search'),
                      onPressed: busy ? null : () => search(scope),
                      icon: const Icon(Icons.manage_search),
                      label: const Text('搜索项目源码'),
                    ),
                  OutlinedButton(
                    onPressed: busy
                        ? null
                        : () => attach(widget.memory?.call()),
                    child: const Text('引用已打开的个人记忆'),
                  ),
                  OutlinedButton(
                    onPressed: busy
                        ? null
                        : () => attach(widget.knowledge?.call()),
                    child: const Text('引用已打开的知识片段'),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              if (widget.memoryAccess != null && widget.tool == null)
                GoalMemoryPanel(
                  key: ValueKey((
                    widget.project.id,
                    widget.project.revision,
                    epoch,
                  )),
                  handle: handle,
                  project: widget.project,
                  current: widget.isCurrent,
                  access: widget.memoryAccess!,
                  source: widget.memory,
                  busy: busy,
                  attach: attach,
                  changed: load,
                ),
              if (memoryOverBudget)
                const Text('每次最多引用 5 条任务记忆，合计 1200 字节。请取消部分选择。'),
              if (tooLong) const Text('问题与资料合计超出本机输入上限，请精简问题或取消部分选择。'),
              Text(
                '已选 ${selected.length} 条 · 未选 ${items.length - selected.length} 条 · 资料 ${utf8.encode(references).length} 字节',
                style: theme.textTheme.labelLarge,
              ),
              const Text('仅在本机临时处理。不会写入会话、长期记忆或发送给远程设备。'),
              if (!local) const Text('请先在工作台选择并启动本机通用模型，再使用总结功能。'),
              TextField(
                key: const ValueKey('sources-question'),
                enabled: !busy && local,
                controller: question,
                maxLines: 3,
                minLines: 1,
                decoration: const InputDecoration(labelText: '想从这些资料了解什么？'),
                onChanged: (_) => setState(() {
                  answer = null;
                  notice = null;
                  reviewedInput = null;
                }),
              ),
              if (selected.isNotEmpty && question.text.trim().isNotEmpty) ...[
                TextButton(
                  key: const ValueKey('sources-preview'),
                  onPressed: busy || memoryOverBudget || promptTooLong
                      ? null
                      : previewSummary,
                  child: Text(reviewedInput == null ? '核对摘要输入' : '收起摘要输入'),
                ),
                if (reviewedInput case final text?) ...[
                  Text(
                    '本机输入 ${utf8.encode(text).length} / $inputLimit 字节 · 输出上限 256 tokens',
                  ),
                  SelectableText(text, key: const ValueKey('sources-wire')),
                ],
              ],
              if (notice != null)
                Text(
                  notice!,
                  key: const ValueKey('sources-notice'),
                  style: TextStyle(color: theme.colorScheme.error),
                ),
              if (asking) const LinearProgressIndicator(),
              if (answer != null) ...[
                const Divider(),
                Text('根据所选资料生成，请对照原文核实', style: theme.textTheme.titleSmall),
                StudioMarkdown(answer!),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: busy ? null : load, child: const Text('刷新资料')),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(asking ? '停止并关闭' : '关闭'),
        ),
        FilledButton(
          key: const ValueKey('sources-ask'),
          onPressed:
              busy ||
                  !local ||
                  selected.isEmpty ||
                  memoryOverBudget ||
                  tooLong ||
                  question.text.trim().isEmpty
              ? null
              : summarize,
          child: const Text('本机总结'),
        ),
      ],
    );
  }
}
