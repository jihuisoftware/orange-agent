import 'dart:async';
// Only the explicitly selected excerpt is materialized in this foreground
// session. Goal progress, membership and version checks are owned by Rust.
import 'dart:convert';

import 'package:flutter/material.dart';

import 'chat_reference.dart';
import 'memory_purpose.dart';
import 'src/rust/api/memory.dart';
import 'src/rust/api/studio.dart' show StudioProject;

class GoalMemoryPanel extends StatefulWidget {
  const GoalMemoryPanel({
    super.key,
    required this.handle,
    required this.project,
    required this.current,
    required this.access,
    required this.source,
    required this.busy,
    required this.attach,
    required this.changed,
  });
  final String handle;
  final StudioProject project;
  final bool Function() current;
  final MemorySelection? Function() access;
  final ChatReference? Function()? source;
  final bool busy;
  final Future<void> Function(ChatReference?) attach;
  final Future<void> Function() changed;
  @override
  State<GoalMemoryPanel> createState() => _GoalMemoryState();
}

class _GoalMemoryState extends State<GoalMemoryPanel> {
  bool working = false;
  String query = '';
  bool showAll = false;
  bool pinned = false;
  String purpose = 'reference';
  String? expires;
  String date(String seconds) =>
      DateTime.fromMillisecondsSinceEpoch(int.parse(seconds) * 1000)
          .toLocal()
          .toString()
          .substring(0, 16);

  void choose(GoalMemoryCard row) => setState(() {
    target = row;
    pinned = row.pinned;
    purpose = row.purpose ?? 'reference';
    expires = row.expiresUnix;
  });
  Timer? guard;
  @override
  void dispose() {
    guard?.cancel();
    super.dispose();
  }

  void watch(ChatReference source) {
    guard?.cancel();
    guard = Timer(const Duration(seconds: 2), () async {
      if (!mounted || !identical(pending, source)) return;
      final ok = active && await source.valid();
      if (!mounted || !identical(pending, source)) return;
      if (!ok || !active) {
        close();
        return;
      }
      watch(source);
    });
  }

  List<GoalMemoryCard> cards = [];
  String? notice;
  ChatReference? pending;
  GoalMemoryCard? target;
  bool get active => mounted && widget.current();
  bool get locked => widget.busy || working;

  Future<void> invoke(Future<void> Function() action) async {
    if (!active || locked) return;
    setState(() {
      working = true;
      notice = null;
    });
    try {
      await action();
    } catch (_) {
      if (mounted) {
        setState(() {
          pending = null;
          target = null;
          cards = [];
          notice = '任务、版本或授权已变化。请重新授权原个人记忆空间，再核对任务。';
        });
      }
    } finally {
      if (mounted) setState(() => working = false);
    }
  }

  Future<void> list(bool binding) async {
    final source = binding ? widget.source?.call() : null;
    if (binding && (source?.excerpt == null || !await source!.valid())) {
      if (active) setState(() => notice = '先在个人记忆中打开一条已确认的记录或选段。');
      return;
    }
    if (!active) return;
    if (source != null && utf8.encode(source.text).length > 1200) {
      setState(() => notice = '请在个人记忆中选择不超过 1200 字节的片段。');
      return;
    }
    final rows = await listGoalMemoryCardsV3(
      handle: widget.handle,
      projectId: widget.project.id,
      projectRevision: widget.project.revision,
      includeUnbound: binding,
    );
    if (!active) return;
    if (source != null && !await source.valid()) {
      throw StateError('source changed');
    }
    if (!active) return;
    guard?.cancel();
    if (source != null && rows.isNotEmpty) watch(source);
    setState(() {
      query = '';
      showAll = false;
      cards = rows;
      pending = rows.isEmpty ? null : source;
      target = null;
      if (rows.isEmpty) {
        notice = binding ? '没有可绑定的个人任务。请先保存一个文本目标。' : '本项目尚未绑定任务记忆。';
      }
    });
  }

  Future<void> confirm() async {
    final source = pending;
    final row = target!;
    if (source != null) {
      final access = widget.access();
      if (access == null || !await source.valid() || !active) {
        throw StateError('access changed');
      }
      await bindGoalMemoryV3(
        handle: widget.handle,
        target: row.target,
        selection: access,
        excerpt: source.excerpt!,
        purpose: purpose == 'reference' ? null : purpose,
        pinned: pinned,
        expiresUnix: expires,
        confirmed: true,
      );
    } else {
      await unlinkGoalMemory(
        handle: widget.handle,
        target: row.target,
        confirmed: true,
      );
    }
    if (active) await widget.changed();
  }

  Future<void> use(GoalMemoryCard row) async {
    final selection = widget.access();
    if (selection == null) {
      setState(() => notice = '请先授权原个人记忆空间，再读取此任务的记忆。');
      return;
    }
    final access = widget.access;
    final current = widget.current;
    final handle = widget.handle;
    Future<MemoryExcerpt> read() => readGoalMemory(
      handle: handle,
      target: row.target,
      selection: selection,
    );
    final value = await read();
    if (!active || widget.busy) return;
    final ref = ChatReference(
      '${row.purpose == null ? "任务记忆" : memoryLabel(row.purpose)} · ${row.title} · v${value.version}',
      value.text,
      () async {
        if (!current() || access()?.sessionToken != selection.sessionToken) {
          return false;
        }
        final fresh = await read();
        return current() &&
            access()?.sessionToken == selection.sessionToken &&
            fresh == value;
      },
      binding: row.target.binding,
      memoryPurpose: memoryBucket(row.purpose, value.text),
    );
    await widget.attach(ref);
  }

  void close() {
    guard?.cancel();
    setState(() {
      notice = null;
      pending = null;
      target = null;
      cards = [];
    });
  }

  @override
  Widget build(BuildContext context) {
    final filtered = cards
        .where(
          (row) =>
              row.title.toLowerCase().contains(query) ||
              memoryLabel(row.purpose).contains(query),
        )
        .toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 8,
          children: [
            TextButton.icon(
              key: const ValueKey('task-memory-list'),
              onPressed: locked ? null : () => invoke(() => list(false)),
              icon: const Icon(Icons.bookmarks_outlined),
              label: const Text('本项目的任务记忆'),
            ),
            TextButton(
              key: const ValueKey('task-memory-bind'),
              onPressed: locked ? null : () => invoke(() => list(true)),
              child: const Text('将已打开的记忆绑定到任务'),
            ),
          ],
        ),
        if (working) const LinearProgressIndicator(),
        if (notice case final text?) Text(text),
        if (cards.isNotEmpty) ...[
          if (target case final selected?) ...[
            Text('${widget.project.title} · ${selected.title}'),
            if (pending case final source?) ...[
              Text('${source.title} · v${source.excerpt!.version}'),
              SelectableText(source.text),
              DropdownButtonFormField<String>(
                key: const ValueKey('task-memory-purpose'),
                decoration: const InputDecoration(labelText: '此片段在本项目中的用途'),
                initialValue: purpose,
                isExpanded: true,
                items: [
                  for (final option in memoryPurposes.entries)
                    DropdownMenuItem(
                      value: option.key,
                      child: Text(option.value),
                    ),
                ],
                onChanged: locked
                    ? null
                    : (v) {
                        if (v != null) setState(() => purpose = v);
                      },
              ),
              if (isFact(purpose)) const Text('原会话归档后需重新绑定，个人记忆原文仍保留。'),
              if (isFact(purpose))
                const Text(
                  '请使用“主题=内容”，如“部署地区=日本”。主题最多 48 字节，整条最多 200 字节。同一主题有不同值时需手动选择。',
                ),
              if (isFact(purpose) && memoryBucket(purpose, source.text) == null)
                const Text('请在个人记忆中修正原文或重新选段后绑定。')
              else if (isPreference(purpose) && !isFact(purpose))
                const Text('询问项目记忆时，若同类偏好有不同内容，需手动选择本次使用哪一条。'),
              CheckboxListTile(
                title: const Text('在本项目的任务记忆中置顶'),
                contentPadding: EdgeInsets.zero,
                value: pinned,
                onChanged: locked ? null : (v) => setState(() => pinned = v!),
              ),
              Text(
                expires == null ? '此引用不设到期时间' : '引用到期时间 · ${date(expires!)}',
              ),
              Wrap(
                children: [
                  for (final days in [7, 30, 0])
                    TextButton(
                      onPressed: locked
                          ? null
                          : () => setState(() {
                              expires = days == 0
                                  ? null
                                  : (DateTime.now().millisecondsSinceEpoch ~/
                                                1000 +
                                            days * 86400)
                                        .toString();
                            }),
                      child: Text(days == 0 ? '不设期限' : '$days 天后到期'),
                    ),
                ],
              ),
              const Text('只保存版本引用，不复制正文。以后每次引用仍需授权，不会自动发送。'),
            ] else
              const Text('解除关联会清除本页已选资料，不删除原记忆或任务。'),
            FilledButton(
              onPressed:
                  locked ||
                      (pending != null &&
                          isFact(purpose) &&
                          memoryBucket(purpose, pending!.text) == null) ||
                      (pending != null &&
                          expires != null &&
                          int.parse(expires!) <=
                              DateTime.now().millisecondsSinceEpoch ~/ 1000)
                  ? null
                  : () => invoke(confirm),
              child: Text(
                pending == null
                    ? '确认解除绑定'
                    : selected.target.binding == null
                    ? '确认绑定到此任务'
                    : '确认替换原引用',
              ),
            ),
          ] else ...[
            if (pending != null) const Text('选择本项目的任务或尚未绑定的个人文本目标。'),
            if (cards.length > 5)
              TextField(
                key: ValueKey(pending == null),
                enabled: !locked,
                autocorrect: false,
                enableSuggestions: false,
                decoration: const InputDecoration(labelText: '按任务名或用途筛选'),
                onChanged: (text) => setState(() {
                  query = text.trim().toLowerCase();
                  showAll = false;
                }),
              ),
            if (filtered.isEmpty) const Text('没有匹配任务。'),
            for (final row in filtered.take(showAll ? filtered.length : 5))
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(row.pinned ? "置顶 · ${row.title}" : row.title),
                subtitle: Text(
                  row.expired
                      ? '引用已过期，请重新绑定'
                      : row.changed
                      ? '目标已修改，请重新绑定'
                      : '${row.purpose == null ? "" : "${memoryLabel(row.purpose)} · "}进度 ${row.finished}/${row.total}${row.uncertain ? " · 待核对" : ""}${row.memoryVersion == null ? "" : " · 记忆 v${row.memoryVersion}"}${row.expiresUnix == null ? "" : " · ${date(row.expiresUnix!)} 到期"}',
                ),
                trailing: pending != null
                    ? TextButton(
                        onPressed: locked ? null : () => choose(row),
                        child: Text(row.target.binding == null ? '选择' : '替换'),
                      )
                    : Wrap(
                        children: [
                          TextButton(
                            onPressed: locked || row.expired || row.changed
                                ? null
                                : () => invoke(() => use(row)),
                            child: const Text('引用'),
                          ),
                          IconButton(
                            tooltip: '解除绑定',
                            onPressed: locked ? null : () => choose(row),
                            icon: const Icon(Icons.link_off),
                          ),
                        ],
                      ),
              ),
          ],
          if (target == null && filtered.length > 5)
            TextButton(
              onPressed: locked
                  ? null
                  : () => setState(() => showAll = !showAll),
              child: Text(showAll ? '只看前 5 项' : '显示全部匹配任务'),
            ),
          TextButton(
            onPressed: locked ? null : close,
            child: const Text('收起任务记忆'),
          ),
        ],
      ],
    );
  }
}
