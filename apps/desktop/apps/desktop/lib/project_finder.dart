// Project-scoped, local retrieval. No model, dispatch ticket, or write handle.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';

import 'chat_reference.dart';
import 'memory_purpose.dart';
import 'src/rust/api/host.dart' show HostWorkspaceRef;
import 'src/rust/api/knowledge.dart';
import 'src/rust/api/memory.dart';
import 'src/rust/api/studio.dart';

class SourceItem {
  const SourceItem(this.ref, {this.head, this.ordinal, this.coverage});
  final String? coverage;
  final ChatReference ref;
  final SessionHead? head;
  final int? ordinal;

  // Each group check covers all of its result IDs. Keep the deduplication
  // scoped to this pass so a later use always re-reads the original sources.
  static Future<bool> validate(
    Iterable<SourceItem> rows,
    bool Function() current,
  ) async {
    final checked = Set<Future<bool> Function()>.identity();
    for (final row in rows.toList()) {
      if (!current()) return false;
      if (checked.add(row.ref.revalidate) && !await row.ref.valid()) {
        return false;
      }
    }
    return current();
  }
}

enum _Source {
  history('会话'),
  memories('任务记忆'),
  knowledge('知识库');

  const _Source(this.label);
  final String label;
}

bool _sameMemory(MemorySelection a, MemorySelection? b) =>
    b != null &&
    a.scopeId == b.scopeId &&
    a.sessionToken == b.sessionToken &&
    listEquals(a.sources.workspaceIds, b.sources.workspaceIds) &&
    listEquals(a.sources.memoryTokens, b.sources.memoryTokens);

/// Captures the exact grants selected when the search started. Revalidation
/// remains usable after the finder closes and the summary takes ownership.
class _Search {
  _Search(this.owner, this.text, Set<_Source> enabled)
    : history = enabled.contains(_Source.history),
      memory = enabled.contains(_Source.memories)
          ? owner.memoryAccess?.call()
          : null,
      collection = enabled.contains(_Source.knowledge)
          ? owner.collection
          : null {
    if (!owner.current() ||
        owner.project.locked ||
        enabled.contains(_Source.memories) && memory == null ||
        enabled.contains(_Source.knowledge) && collection == null) {
      throw StateError('selection changed');
    }
  }

  final ProjectFinder owner;
  final String text;
  final bool history;
  final MemorySelection? memory;
  final KnowledgeScope? collection;
  String get handle => owner.handle;
  StudioProject get project => owner.project;
  bool get scopeCurrent =>
      owner.current() &&
      (memory == null || _sameMemory(memory!, owner.memoryAccess?.call())) &&
      (collection == null || collection == owner.collection);

  Future<bool> current() async {
    if (!scopeCurrent) return false;
    final rows = await studioProjects(handle: handle);
    return scopeCurrent && rows.contains(project);
  }

  Future<List<SourceItem>> turns() async {
    final matches = await searchStudioTurns(
      handle: handle,
      projectId: project.id,
      projectRevision: project.revision,
      query: text,
    );
    if (matches.length > 8 || !scopeCurrent) {
      throw StateError('history changed');
    }
    final versions = matches.map((h) => h.head).toSet();
    Future<bool> validHistory() async {
      if (!owner.current()) return false;
      final heads = await studioSessions(
        handle: handle,
        projectId: project.id,
        query: '',
        archived: false,
      );
      return owner.current() && heads.toSet().containsAll(versions);
    }

    return matches.map((hit) {
      final h = hit.head;
      if (h.projectId != project.id ||
          h.unconfirmed ||
          h.archived ||
          hit.ordinal < 1 ||
          hit.ordinal > h.turnCount ||
          hit.excerpt.isEmpty) {
        throw StateError('invalid match');
      }
      final kind = hit.answer ? '回答' : '提问';
      return SourceItem(
        ChatReference(
          '${h.title} · 第 ${hit.ordinal} 轮 · $kind',
          hit.excerpt,
          validHistory,
        ),
        head: h,
        ordinal: hit.ordinal,
      );
    }).toList();
  }

  Future<List<SourceItem>> memories() async {
    final selected = memory!;
    final query = ProjectRecallQuery(
      projectId: project.id,
      projectRevision: project.revision,
      selection: selected,
      question: text,
    );
    final hits = await recallProjectMemoriesV2(handle: handle, query: query);
    if (!scopeCurrent ||
        hits.length > 5 ||
        hits.map((h) => h.receipt).toSet().length != hits.length ||
        hits.fold<int>(0, (n, h) => n + utf8.encode(h.excerpt.text).length) >
            1200) {
      throw StateError('invalid memory scope');
    }
    final receipts = hits.map((h) => h.receipt).toList();
    Future<bool> validMemories() async {
      bool valid() =>
          owner.current() && _sameMemory(selected, owner.memoryAccess?.call());
      if (!valid()) return false;
      final fresh = await recallProjectMemoriesV2(handle: handle, query: query);
      return valid() &&
          listEquals(receipts, fresh.map((h) => h.receipt).toList());
    }

    return hits.map((hit) {
      final link = hit.target;
      if (link.projectId != project.id ||
          link.projectRevision != project.revision ||
          link.binding == null ||
          hit.excerpt.text.isEmpty) {
        throw StateError('unbound memory');
      }
      return SourceItem(
        ChatReference(
          '${hit.pinned ? "置顶 · " : ""}${hit.goalTitle} · ${memoryLabel(hit.purpose)} v${hit.excerpt.version}${hit.clipped ? " · 摘录" : ""}${(hit.alternatives ?? 0) > 0 ? " · 同一主题单选" : ""}',
          hit.excerpt.text,
          validMemories,
          binding: link.binding,
          memoryPurpose: memoryBucket(hit.purpose, hit.excerpt.text),
          excerpt: hit.excerpt,
        ),
      );
    }).toList();
  }

  Future<({List<SourceItem> items, String? notice})> knowledge(
    bool Function() live,
  ) async {
    final selected = collection!;
    final page = await searchHybridKnowledge(
      handle: handle,
      selection: selected.selection,
      query: text,
      path: selected.path,
      limit: 5,
    );
    if (!scopeCurrent ||
        page.hits.length > 5 ||
        (selected.path != null &&
            page.hits.any((hit) => hit.path != selected.path))) {
      throw StateError('collection changed');
    }
    final items = <SourceItem>[];
    for (final hit in page.hits) {
      bool valid() => owner.current() && selected == owner.collection;
      Future<KnowledgePassage> read() => readKnowledgeCitation(
        handle: handle,
        selection: selected.selection,
        hitId: hit.hitId,
        expectedSha256: hit.sourceSha256,
      );
      if (!live() || !valid()) throw StateError('collection closed');
      final passage = await read();
      if (!live() ||
          !valid() ||
          passage.citation != hit ||
          passage.startByte != hit.startByte ||
          passage.endByte != hit.endByte ||
          passage.text.trim().isEmpty ||
          utf8.encode(passage.text).length !=
              int.parse(hit.endByte) - int.parse(hit.startByte)) {
        throw StateError('citation changed');
      }
      items.add(
        SourceItem(
          ChatReference(
            '${hit.path} · 字节 ${passage.startByte}–${int.parse(passage.endByte) - 1}',
            passage.text,
            () async {
              if (!valid()) return false;
              final next = await read();
              return valid() && next == passage;
            },
          ),
        ),
      );
    }
    final detail = [
      if (page.truncated) '仅显示前 5 个知识片段',
      if (page.unavailableSources > 0) '${page.unavailableSources} 个文件暂不可用',
    ];
    return (items: items, notice: detail.isEmpty ? null : detail.join(' · '));
  }
}

class ProjectFinder extends StatefulWidget {
  const ProjectFinder({
    super.key,
    required this.handle,
    required this.project,
    required this.current,
    this.scope,
    this.memoryAccess,
    this.knowledgeAccess,
  });
  final String handle;
  final StudioProject project;
  final HostWorkspaceRef? scope;
  final bool Function() current;
  final MemorySelection? Function()? memoryAccess;
  final KnowledgeScope? Function()? knowledgeAccess;

  KnowledgeScope? get collection {
    final selection = knowledgeAccess?.call();
    final grant = scope;
    if (grant == null ||
        grant.workspaceId != project.workspaceId ||
        selection == null ||
        selection.selection.workspaceId != grant.workspaceId ||
        selection.selection.sessionToken != grant.sessionToken) {
      return null;
    }
    return selection;
  }

  @override
  State<ProjectFinder> createState() => _FinderState();
}

class _FinderState extends State<ProjectFinder> with WidgetsBindingObserver {
  final input = TextEditingController();
  final enabled = {_Source.history};
  final groups = <_Source, List<SourceItem>>{};
  final selected = <SourceItem>{};
  String? note;
  bool busy = false;
  int epoch = 0;
  Timer? timer;
  _Search? search;
  ({SourceItem row, StudioTurn turn})? expanded;
  bool live(int n) => mounted && n == epoch;
  void reset([String? message]) {
    epoch++;
    timer?.cancel();
    groups.clear();
    expanded = null;
    selected.clear();
    search = null;
    busy = false;
    note = message;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    reset();
    input.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed && mounted) {
      input.clear();
      setState(() {
        enabled.clear();
        reset('窗口已失焦，已清除搜索和临时资料。');
      });
    }
  }

  void stale(int n) {
    if (!live(n)) return;
    setState(() {
      if (widget.memoryAccess?.call() == null) enabled.remove(_Source.memories);
      if (widget.collection == null) enabled.remove(_Source.knowledge);
      reset('项目、资料或授权发生变化，已清除结果。请重新核对来源。');
    });
  }

  Future<bool> validate(int n, _Search job, Iterable<SourceItem> rows) async {
    if (!live(n) || !await job.current()) return false;
    return SourceItem.validate(rows, () => live(n) && job.scopeCurrent);
  }

  void monitor(int n, _Search job) {
    timer = Timer(const Duration(seconds: 2), () async {
      try {
        if (!live(n)) return;
        final refs = groups.values
            .expand((x) => x)
            .where((row) => row.head == null);
        if (!await validate(n, job, refs)) return stale(n);
        if (live(n)) monitor(n, job);
      } catch (_) {
        stale(n);
      }
    });
  }

  Future<void> find() async {
    if (busy || enabled.isEmpty) return;
    final term = input.text.trim();
    if (term.isEmpty ||
        utf8.encode(term).length > 256 ||
        term.contains(RegExp(r'[\x00-\x1f\x7f]'))) {
      setState(() => reset('请输入一行关键词，最多 256 个 UTF-8 字节。'));
      return;
    }
    setState(() {
      reset();
      busy = true;
    });
    final n = epoch;
    try {
      final job = _Search(widget, term, enabled);
      if (!await job.current()) return stale(n);
      final found = <_Source, List<SourceItem>>{};
      String? detail;
      if (job.history && live(n)) found[_Source.history] = await job.turns();
      if (job.memory != null && live(n)) {
        found[_Source.memories] = await job.memories();
      }
      if (job.collection != null && live(n)) {
        final result = await job.knowledge(() => live(n));
        found[_Source.knowledge] = result.items;
        detail = result.notice;
      }
      if (!live(n)) return;
      final all = found.values.expand((rows) => rows);
      if (!await validate(n, job, all.where((row) => row.head == null))) {
        return stale(n);
      }
      setState(() {
        search = job;
        groups.addAll(found);
        note = all.isEmpty ? ['没有匹配的资料。', ?detail].join(' ') : detail;
        busy = false;
      });
      monitor(n, job);
    } catch (_) {
      stale(n);
    }
  }

  Future<void> expand(SourceItem row) async {
    final job = search;
    final header = row.head;
    final ordinal = row.ordinal;
    if (busy || job == null || header == null || ordinal == null) return;
    if (expanded?.row == row) {
      setState(() => expanded = null);
      return;
    }
    final n = epoch;
    setState(() {
      expanded = null;
      busy = true;
    });
    try {
      if (!job.scopeCurrent) return stale(n);
      final turn = await readStudioMatch(
        handle: widget.handle,
        projectRevision: widget.project.revision,
        session: header,
        ordinal: ordinal,
      );
      if (!await validate(n, job, [row])) return stale(n);
      setState(() {
        expanded = (row: row, turn: turn);
        busy = false;
      });
    } catch (_) {
      stale(n);
    }
  }

  Future<void> useSelected() async {
    final job = search;
    if (job == null || busy || selected.isEmpty) return;
    final n = ++epoch;
    timer?.cancel();
    final rows = selected.toList();
    setState(() => busy = true);
    try {
      if (!await validate(n, job, rows)) return stale(n);
      if (mounted && live(n)) Navigator.pop(context, rows);
    } catch (_) {
      stale(n);
    }
  }

  @override
  Widget build(BuildContext context) {
    final memory = widget.memoryAccess?.call() != null;
    final knowledge = widget.collection != null;
    final bytes = selected.fold<int>(
      0,
      (sum, row) => sum + utf8.encode(row.ref.text).length,
    );
    return AlertDialog(
      title: Text('查找项目资料 · ${widget.project.title}'),
      content: SizedBox(
        width: 620,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                key: const ValueKey('project-find-input'),
                controller: input,
                autofocus: true,
                enableSuggestions: false,
                autocorrect: false,
                onChanged: (_) => setState(reset),
                onSubmitted: (_) => find(),
                decoration: InputDecoration(
                  labelText: '搜索已授权的项目资料',
                  suffixIcon: IconButton(
                    icon: const Icon(Icons.search),
                    tooltip: '在本机搜索',
                    onPressed: busy || enabled.isEmpty ? null : find,
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                children: [
                  for (final kind in _Source.values)
                    FilterChip(
                      label: Text(kind.label),
                      selected: enabled.contains(kind),
                      onSelected:
                          busy ||
                              (kind == _Source.memories && !memory) ||
                              (kind == _Source.knowledge && !knowledge)
                          ? null
                          : (on) => setState(() {
                              reset();
                              if (on) {
                                enabled.add(kind);
                              } else {
                                enabled.remove(kind);
                              }
                            }),
                    ),
                ],
              ),
              const Text('只查本项目已完成的问答，最多显示 8 处匹配。可另选任务记忆和当前知识库，在本机按相关性检索。'),
              if (!memory) const Text('如需查任务记忆，请先授权个人记忆空间。'),
              if (!knowledge) const Text('如需查知识库，请先打开与本项目目录相同的集合。'),
              if (widget.collection?.path case final file?) Text('知识库只查 $file'),
              if (busy) const LinearProgressIndicator(),
              if (note != null) Text(note!),
              for (final group in groups.entries) ...[
                const Divider(),
                Text(
                  '${group.key.label} · ${group.value.length} 条',
                  style: Theme.of(context).textTheme.titleSmall,
                ),
                for (final row in group.value) ...[
                  CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    value: selected.contains(row),
                    title: Text(row.ref.title),
                    subtitle: Text(row.ref.text),
                    onChanged: busy
                        ? null
                        : (on) => setState(() {
                            if (on == true) {
                              chooseMemorySource(
                                selected,
                                row,
                                (item) => item.ref.memoryPurpose,
                              );
                            } else {
                              selected.remove(row);
                            }
                          }),
                  ),
                  if (row.head != null)
                    TextButton.icon(
                      onPressed: busy ? null : () => expand(row),
                      icon: Icon(
                        expanded?.row == row
                            ? Icons.expand_less
                            : Icons.expand_more,
                      ),
                      label: Text(expanded?.row == row ? '收起原问答' : '查看原问答'),
                    ),
                  if (expanded case final detail? when detail.row == row)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 0, 12, 16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text('仅供核对，加入摘要时只采用上方摘录。'),
                          const SizedBox(height: 8),
                          SelectableText(
                            '提问\n${detail.turn.question}\n\n回答\n${detail.turn.answer}',
                          ),
                        ],
                      ),
                    ),
                ],
              ],
            ],
          ),
        ),
      ),
      actions: [
        Text('已选 ${selected.length} 条 · $bytes 字节'),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: busy || selected.isEmpty ? null : useSelected,
          child: const Text('加入本机摘要'),
        ),
      ],
    );
  }
}
