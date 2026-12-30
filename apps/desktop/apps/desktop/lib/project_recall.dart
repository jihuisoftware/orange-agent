// Foreground memory context. Rust reconstructs the exact excerpts before
// dispatch. Device requests require a separate one-use, full-text review.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import 'chat_gateway.dart';
import 'recall_transfer.dart';
import 'owned_path.dart';
import 'memory_purpose.dart';
import 'memory_fact.dart' show sameMemoryAccess;
import 'src/rust/api/host.dart' show BridgeError;
import 'src/rust/api/memory.dart';
import 'src/rust/api/studio.dart' show StudioProject;
import 'studio_markdown.dart';

class ProjectRecallDialog extends StatefulWidget {
  const ProjectRecallDialog({
    super.key,
    required this.gateway,
    required this.project,
    required this.current,
    required this.access,
    required this.model,
    required this.protocol,
    this.initialQuestion = '',
    this.device,
  });
  final ChatGateway gateway;
  final RecallRoute? device;
  final StudioProject project;
  final bool Function() current;
  final MemorySelection? Function() access;
  final String? model;
  final String protocol, initialQuestion;
  @override
  State<ProjectRecallDialog> createState() => _RecallState();
}

class _RecallState extends State<ProjectRecallDialog>
    with WidgetsBindingObserver {
  final question = TextEditingController();
  List<ProjectRecallHit> matches = const [];
  final selected = <String>{};
  ProjectRecallQuery? query;
  String? notice, answer, ticket;
  bool loading = false, asking = false;
  Timer? debounce, watch;
  RecallTransfer? transfer;
  int epoch = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (widget.initialQuestion.isNotEmpty) {
      question.text = widget.initialQuestion;
      edit(question.text);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    reset();
    question.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed && mounted) {
      setState(() {
        reset();
        question.clear();
        notice = '已清空临时上下文，请重新提问。';
      });
    }
  }

  void reset() {
    epoch++;
    debounce?.cancel();
    watch?.cancel();
    final id = ticket;
    if (id != null) {
      unawaited(widget.gateway.cancelLocal(id).catchError((Object _) {}));
    }
    ticket = null;
    final old = transfer;
    transfer = null;
    old?.discard().ignore();
    matches = const [];
    selected.clear();
    query = null;
    notice = answer = null;
    loading = asking = false;
  }

  bool live(int n) => mounted && epoch == n;
  bool current(ProjectRecallQuery q) {
    final s = widget.access();
    return widget.current() &&
        q.question == question.text.trim() &&
        sameMemoryAccess(s, q.selection) &&
        q.projectId == widget.project.id &&
        q.projectRevision == widget.project.revision;
  }

  void stale(int n, [String message = '记忆、项目或授权已变化。请重新核对来源。']) {
    if (live(n)) {
      setState(() {
        reset();
        notice = message;
      });
    }
  }

  void edit(String value) {
    setState(() {
      reset();
      final text = value.trim();
      if (text.isEmpty) return;
      final selection = widget.access();
      if (selection == null || !widget.current()) {
        notice = '请先在个人记忆中授权原空间。';
        return;
      }
      if (utf8.encode(text).length > 1200) {
        notice = '问题请控制在 1200 个 UTF-8 字节内。';
        return;
      }
      final q = ProjectRecallQuery(
        projectId: widget.project.id,
        projectRevision: widget.project.revision,
        selection: selection,
        question: text,
      );
      query = q;
      loading = true;
      final n = epoch;
      debounce = Timer(const Duration(milliseconds: 320), () => load(n, q));
    });
  }

  Future<List<ProjectRecallHit>> read(ProjectRecallQuery q) =>
      recallProjectMemoriesV2(handle: widget.gateway.handle, query: q);

  Future<void> load(int n, ProjectRecallQuery q) async {
    if (!live(n)) return;
    try {
      if (!current(q)) return stale(n);
      final hits = await read(q);
      if (!live(n)) return;
      if (!current(q) ||
          hits.length > 5 ||
          hits.any(
            (h) =>
                h.target.projectId != q.projectId ||
                h.target.projectRevision != q.projectRevision ||
                h.purpose != null && !memoryPurposes.containsKey(h.purpose) ||
                isPreference(h.purpose) != (h.alternatives != null) ||
                h.target.binding == null,
          ) ||
          hits.map((h) => h.receipt).toSet().length != hits.length ||
          hits.fold<int>(0, (a, h) => a + utf8.encode(h.excerpt.text).length) >
              1200) {
        return stale(n);
      }
      setState(() {
        matches = hits;
        selected.addAll(
          hits.where((h) => (h.alternatives ?? 0) == 0).map((h) => h.receipt),
        );
        loading = false;
        if (hits.isEmpty) notice = '没有匹配的已授权记忆。可更换关键词或先绑定任务记忆。';
      });
      if (hits.isNotEmpty) monitor(n, q);
    } catch (_) {
      stale(n);
    }
  }

  Future<bool> unchanged(int n, ProjectRecallQuery q) async {
    if (!live(n) || !current(q)) return false;
    final hits = await read(q);
    return live(n) &&
        current(q) &&
        hits.length == matches.length &&
        hits.indexed.every(
          (pair) => pair.$2.receipt == matches[pair.$1].receipt,
        );
  }

  void monitor(int n, ProjectRecallQuery q) {
    watch?.cancel();
    watch = Timer(const Duration(seconds: 2), () async {
      if (!live(n)) return;
      try {
        if (!current(q) || (!asking && !await unchanged(n, q))) return stale(n);
        final job = transfer;
        if (job != null &&
            !asking &&
            !await job.valid() &&
            identical(job, transfer)) {
          return stale(n, '设备、授权或有效期已变化，已清空本次内容。');
        }
        if (live(n)) monitor(n, q);
      } catch (_) {
        stale(n);
      }
    });
  }

  Future<void> deviceAction() async {
    final q = query, route = widget.device;
    if (q == null ||
        route == null ||
        loading ||
        asking ||
        selected.isEmpty ||
        answer != null) {
      return;
    }
    final n = epoch;
    final chosen = matches.where((v) => selected.contains(v.receipt)).toList();
    setState(() {
      asking = true;
      notice = null;
    });
    try {
      if (!await unchanged(n, q)) return stale(n);
      final job = transfer;
      if (job == null) {
        final proposal = await RecallTransfer.prepare(
          widget.gateway,
          route,
          q,
          chosen,
        );
        if (!live(n) || !current(q)) {
          await proposal.discard();
          return stale(n);
        }
        transfer = proposal;
        return;
      }
      if (!await job.valid() || !live(n) || !current(q)) return stale(n);
      if (!job.submitted) {
        try {
          await job.confirm();
        } catch (_) {
          if (live(n)) notice = '发送结果未确认。只可查询原任务，不会重新发送。';
          return;
        }
      }
      if (!live(n) || !current(q)) return stale(n);
      final result = await job.read();
      if (!await unchanged(n, q) ||
          !await job.valid() ||
          !live(n) ||
          !current(q)) {
        return stale(n);
      }
      if (result == null) {
        notice = '设备任务尚未完成，请稍后核对。';
      } else {
        answer = result;
      }
    } on BridgeError catch (e) {
      if (!live(n)) return;
      if (transfer?.submitted == true &&
          const {
            'OWNED_UNCONFIRMED',
            'OWNED_UNAVAILABLE',
            'OWNED_TIMEOUT',
          }.contains(e.code)) {
        notice = '设备结果待核对。不会自动重发。';
      } else {
        stale(n, switch (e.code) {
          'MEMORY_DEVICE_PARTIAL' => '设备只接受完整、由本人确认的声明。请改选来源或仅在本机查看。',
          'TEXT_LOCAL_ONLY' => '内容受仅本机保护，不能发给设备。',
          _ => '无法核对来源或配对，已清空本次内容。',
        });
      }
    } on FormatException catch (e) {
      stale(n, e.message);
    } catch (_) {
      stale(n);
    } finally {
      if (live(n)) setState(() => asking = false);
    }
  }

  Future<void> ask() async {
    final q = query;
    final model = widget.model;
    if (q == null || model == null || asking || loading || selected.isEmpty) {
      return;
    }
    final n = epoch;
    final ids = matches
        .where((v) => selected.contains(v.receipt))
        .map((v) => v.receipt)
        .toList();
    setState(() {
      answer = notice = null;
      asking = true;
    });
    try {
      if (!await unchanged(n, q)) return stale(n);
      final api = widget.gateway;
      final connection = await api.localModel();
      if (!live(n)) return;
      if (!current(q) || connection.modelId != model) return stale(n);
      final id = await api.prepareLocal();
      if (!live(n) || !current(q)) {
        await api.cancelLocal(id);
        return stale(n);
      }
      ticket = id;
      final result = await askCodexWithRecall(
        handle: api.handle,
        requestId: id,
        modelId: model,
        protocol: widget.protocol,
        query: q,
        receipts: ids,
      );
      if (!live(n)) return;
      ticket = null;
      if (result.requestId != id ||
          result.route.identity != model ||
          result.route.location != 'managed' ||
          result.route.model != connection.displayName ||
          result.route.protocol != widget.protocol ||
          result.outputLimit != 256 ||
          !await unchanged(n, q)) {
        return stale(n);
      }
      if (live(n)) {
        setState(() {
          answer = result.text;
          asking = false;
        });
      }
    } catch (e) {
      stale(n, switch (e) {
        BridgeError(code: 'CODEX_UNAVAILABLE') => '本机 Codex 当前不可用。没有切换引擎。',
        BridgeError(code: 'CHAT_LIMIT') => '上下文过长。请减少来源或缩短问题后再试。',
        BridgeError(code: 'MEMORY_PREFERENCE_CONFLICT') => '同一主题只能选择一条，请重新核对。',
        _ => '无法核对本机回答或来源，已清空临时内容。',
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final chosen = matches.where((h) => selected.contains(h.receipt)).toList();
    return AlertDialog(
      title: Text('${widget.project.title} · 询问项目记忆'),
      content: SizedBox(
        width: 580,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text('只从本项目已授权的任务中查找。按相关性提取原文，置顶优先。发送前可调整来源。'),
              const SizedBox(height: 12),
              TextField(
                key: const ValueKey('recall-question'),
                controller: question,
                enabled: !asking && transfer == null,
                autofocus: true,
                autocorrect: false,
                enableSuggestions: false,
                maxLines: 3,
                minLines: 1,
                onChanged: edit,
                decoration: const InputDecoration(
                  labelText: '想查找什么？',
                  hintText: '例如：上次修复时有哪些约束？',
                ),
              ),
              if (loading || asking) const LinearProgressIndicator(),
              if (notice != null) Text(notice!),
              if (matches.any((h) => (h.alternatives ?? 0) > 0))
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Text(
                    matches.any(
                          (h) => (h.alternatives ?? 0) > 0 && isFact(h.purpose),
                        )
                        ? '同一主题有不同内容，已取消默认选择。每个冲突主题只能选一条。请在个人记忆中纠正或删除原文，修改后重新绑定。'
                        : '同类偏好有不同内容，已取消默认选择。每类只能选一条。请在个人记忆中核对原文。',
                  ),
                ),
              for (final hit in matches)
                Card(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      CheckboxListTile(
                        key: ValueKey('recall-source-${hit.target.goalId}'),
                        title: Text(
                          '${selected.contains(hit.receipt) ? "[${chosen.indexOf(hit) + 1}] " : ""}${hit.goalTitle}',
                        ),
                        subtitle: Text(
                          '${memoryLabel(hit.purpose)}${(hit.alternatives ?? 0) > 0 ? "（共 ${hit.alternatives! + 1} 种）" : ""} · ${hit.pinned ? "置顶 · " : ""}记忆 v${hit.excerpt.version} · 字节 ${hit.excerpt.startByte}–${hit.excerpt.startByte + utf8.encode(hit.excerpt.text).length - 1}${hit.clipped ? " · 摘录" : ""}',
                        ),
                        value: selected.contains(hit.receipt),
                        onChanged: asking || transfer != null
                            ? null
                            : (on) => setState(() {
                                if (on == true) {
                                  chooseMemorySource(selected, hit.receipt, (
                                    id,
                                  ) {
                                    final item = matches.firstWhere(
                                      (m) => m.receipt == id,
                                    );
                                    return memoryBucket(
                                      item.purpose,
                                      item.excerpt.text,
                                    );
                                  });
                                } else {
                                  selected.remove(hit.receipt);
                                }
                                answer = null;
                              }),
                      ),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
                        child: SelectableText(hit.excerpt.text),
                      ),
                    ],
                  ),
                ),
              if (chosen.isNotEmpty)
                Text(
                  '已选 ${chosen.length} 条 · ${chosen.fold<int>(0, (a, v) => a + utf8.encode(v.excerpt.text).length)} / 1200 字节',
                ),
              if (widget.device != null) ...[
                if (transfer case final job?) ...[
                  Text('自有 9B · ${job.review.destination} · 最多 256 输出 token'),
                  if (!job.submitted) ...[
                    const Text('请核对下面的完整外发文本。设备将临时保留结果，关闭此窗口后不可重新查看本次记忆回答。'),
                    SelectableText(
                      job.review.question!,
                      key: const ValueKey('recall-device-payload'),
                    ),
                    TextButton(
                      onPressed: asking
                          ? null
                          : () {
                              job.discard().ignore();
                              setState(() => transfer = null);
                            },
                      child: const Text('取消发送并改选'),
                    ),
                  ] else if (answer == null)
                    SelectableText('原任务编号 ${job.review.reviewId}'),
                ] else
                  const Text('设备仅可引用完整的本人声明。预览不会发送内容。'),
              ] else if (widget.model == null)
                const Text('可预览记忆。提问需先连接本机通用模型。'),
              if (answer case final value?) ...[
                const Divider(),
                Text(
                  widget.device == null
                      ? '本机回答 · 请对照上方原文核实'
                      : '9B 回答 · 请核对原文与编号',
                ),
                StudioMarkdown(value),
              ],
              if (widget.device == null) const Text('仅在本机临时处理。不会写入会话或发送给其他设备。'),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(asking && widget.device == null ? '停止并关闭' : '关闭'),
        ),
        if (widget.device != null)
          FilledButton(
            key: const ValueKey('recall-device'),
            onPressed: asking || loading || chosen.isEmpty || answer != null
                ? null
                : deviceAction,
            child: Text(
              transfer == null
                  ? '预览发给 9B 的内容'
                  : transfer!.submitted
                  ? '仅核对原任务'
                  : '仅批准本次发送',
            ),
          )
        else
          FilledButton(
            key: const ValueKey('recall-ask'),
            onPressed:
                asking || loading || chosen.isEmpty || widget.model == null
                ? null
                : ask,
            child: const Text('询问本机 Codex'),
          ),
      ],
    );
  }
}
