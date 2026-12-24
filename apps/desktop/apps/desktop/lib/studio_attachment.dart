import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import 'chat_gateway.dart';
import 'src/rust/api/host.dart';
import 'src/rust/api/studio.dart';
import 'studio_markdown.dart';

/// A temporary selection under one project grant. Neither excerpts nor answers
/// are submitted to the saved conversation or a remote destination.
class StudioAttachmentDialog extends StatefulWidget {
  const StudioAttachmentDialog({
    super.key,
    required this.gateway,
    required this.projectId,
    required this.scope,
  });
  final ChatGateway gateway;
  final String projectId;
  final HostWorkspaceRef scope;
  @override
  State<StudioAttachmentDialog> createState() => _StudioAttachmentDialogState();
}

class _StudioAttachmentDialogState extends State<StudioAttachmentDialog>
    with WidgetsBindingObserver {
  static const maximum = 6;
  final path = TextEditingController();
  final question = TextEditingController();
  final keyword = TextEditingController();
  bool codex = false;
  String get term => keyword.text.trim();
  bool get validTerm =>
      term.isNotEmpty &&
      utf8.encode(term).length <= 128 &&
      !RegExp(r'[\x00-\x1f\x7f-\x9f]').hasMatch(term);
  List<int> get hits => [
    for (final (index, file) in files.indexed)
      if (validTerm && file.text.contains(term)) index,
  ];
  bool get canAsk =>
      question.text.trim().isNotEmpty && !over && (!codex || hits.isNotEmpty);
  final scroll = ScrollController();
  List<String> matches = const [];
  StudioReferencePlan? selection;
  int focused = 0;
  bool adding = true;
  bool busy = false;
  bool asking = false;
  Timer? timer;
  String? answer, notice, request;
  int generation = 0;
  bool live(int n) => mounted && n == generation;
  String get handle => widget.gateway.handle;
  List<StudioAttachment> get files => selection?.files ?? const [];
  List<String> get names => [for (final file in files) file.path];
  int get used =>
      (selection?.usedBytes ?? 0) + utf8.encode(question.text.trim()).length;
  bool get over => used > (selection?.limitBytes ?? 0);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didUpdateWidget(StudioAttachmentDialog oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.projectId != widget.projectId ||
        oldWidget.scope != widget.scope ||
        oldWidget.gateway.handle != handle) {
      reset(oldWidget.gateway);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    reset();
    path.dispose();
    question.dispose();
    keyword.dispose();
    scroll.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed && mounted) {
      setState(reset);
      if (ModalRoute.of(context)?.isCurrent == true) {
        Navigator.of(context).pop();
      }
    }
  }

  Future<void> cancel(ChatGateway gateway, String id) async {
    try {
      await gateway.cancelLocal(id);
    } catch (_) {
      // A finished reservation may already be gone. Generation also fences late replies.
    }
  }

  void reset([ChatGateway? previous]) {
    ++generation;
    if (request case final id?) {
      unawaited(cancel(previous ?? widget.gateway, id));
    }
    request = null;
    timer?.cancel();
    matches = const [];
    selection = null;
    focused = 0;
    adding = true;
    answer = null;
    notice = null;
    busy = false;
    asking = false;
    path.clear();
    question.clear();
    keyword.clear();
    codex = false;
  }

  void withdraw([String message = '文件内容或访问权限已变化。请重新选择文件。']) {
    setState(() {
      reset();
      notice = message;
    });
    top();
  }

  void top() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && scroll.hasClients) scroll.jumpTo(0);
    });
  }

  Future<StudioReferencePlan> preview(List<String> paths) => studioReferences(
    handle: handle,
    projectId: widget.projectId,
    scope: widget.scope,
    paths: paths,
  );

  Future<bool> activeDirectory() async {
    final project = widget.projectId;
    final scope = widget.scope;
    final linked = (await studioProjects(handle: handle)).any(
      (p) => p.id == project && !p.locked && p.workspaceId == scope.workspaceId,
    );
    return linked &&
        mounted &&
        (await listWorkspaces(handle: handle, includeRevoked: false)).any(
          (w) =>
              w.workspaceId == scope.workspaceId &&
              w.permissionVersion == scope.permissionVersion &&
              w.sessionAccess &&
              w.permissionActive &&
              w.sessionToken == scope.sessionToken,
        );
  }

  void monitor(int n) {
    timer?.cancel();
    if (selection == null && matches.isEmpty) return;
    timer = Timer(const Duration(seconds: 2), () async {
      if (!live(n)) return;
      try {
        final snapshot = selection;
        final valid = snapshot == null
            ? await activeDirectory()
            : (await preview(names)).fingerprint == snapshot.fingerprint;
        if (!live(n)) return;
        if (!valid) {
          withdraw();
          return;
        }
        monitor(n);
      } catch (_) {
        if (live(n)) withdraw();
      }
    });
  }

  int start({bool infer = false}) {
    timer?.cancel();
    setState(() {
      busy = true;
      asking = infer;
      answer = null;
      matches = const [];
      notice = null;
    });
    return ++generation;
  }

  void finish(int n) {
    if (!live(n)) return;
    setState(() {
      busy = false;
      asking = false;
      request = null;
    });
    monitor(n);
  }

  Future<void> browse() async {
    if (busy) return;
    final n = start();
    try {
      final pattern = path.text.trim();
      final rows = await studioFiles(
        handle: handle,
        projectId: widget.projectId,
        scope: widget.scope,
        pattern: pattern.isEmpty ? '**' : pattern,
      );
      if (live(n)) {
        setState(() {
          matches = rows;
          notice = rows.isEmpty ? '未找到可预览文件，可以输入具体的相对路径。' : null;
        });
      }
    } catch (_) {
      if (live(n)) withdraw('无法列出文件，请核对目录授权或匹配规则。');
    } finally {
      finish(n);
    }
  }

  Future<void> choose(String name) async {
    if (busy || name.isEmpty) return;
    if (names.any((f) => f.toLowerCase() == name.toLowerCase())) {
      setState(() => notice = '这份文件已选中。');
      return;
    }
    if (files.length >= maximum) return;
    await update([...names, name], name);
  }

  Future<void> remove(String name) async {
    if (busy) return;
    final next = names..remove(name);
    if (next.isEmpty) {
      setState(reset);
      top();
      return;
    }
    await update(next, next.first);
  }

  Future<void> update(List<String> next, String focus) async {
    final before = files;
    final n = start();
    try {
      final snapshot = await preview(next);
      if (!live(n)) return;
      if (snapshot.files.length != next.length ||
          before
              .where((f) => next.contains(f.path))
              .any(
                (old) => !snapshot.files.any(
                  (f) => f.path == old.path && f.sha256 == old.sha256,
                ),
              )) {
        withdraw();
        return;
      }
      setState(() {
        selection = snapshot;
        focused = next.indexOf(focus);
        adding = false;
        path.clear();
      });
      top();
    } on BridgeError catch (e) {
      if (!live(n)) return;
      if (e.code == 'STUDIO_FILE_TYPE' ||
          e.code == 'STUDIO_FILE_CHANGED' ||
          e.code == 'STUDIO_EMPTY_EXCERPT' ||
          e.code == 'STUDIO_SELECTION') {
        if (before.isNotEmpty) {
          try {
            final fresh = await preview(names);
            if (!live(n)) return;
            if (fresh.fingerprint != selection?.fingerprint) {
              withdraw();
              return;
            }
          } catch (_) {
            if (live(n)) withdraw();
            return;
          }
        }
        setState(() => notice = '文件不可用。请选择授权目录内有可读内容的 UTF-8 文本或代码。');
      } else {
        withdraw();
      }
    } catch (_) {
      if (live(n)) withdraw();
    } finally {
      finish(n);
    }
  }

  Future<void> ask() async {
    final bundle = selection;
    final text = question.text.trim();
    if (busy || bundle == null || !canAsk || adding) return;
    final search = codex;
    final approvedTerm = term;
    final gateway = widget.gateway;
    final n = start(infer: true);
    try {
      final model = await gateway.localModel();
      if (!live(n)) return;
      final id = await gateway.prepareLocal();
      if (!live(n)) {
        await cancel(gateway, id);
        return;
      }
      request = id;
      final output = search
          ? await searchStudioReferences(
              handle: handle,
              projectId: widget.projectId,
              scope: widget.scope,
              plan: bundle,
              requestId: id,
              modelId: model.modelId,
              question: text,
              term: approvedTerm,
            )
          : await askStudioReferences(
              handle: handle,
              projectId: widget.projectId,
              scope: widget.scope,
              plan: bundle,
              requestId: id,
              modelId: model.modelId,
              question: text,
            );
      if (!live(n)) return;
      setState(() => answer = output);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (live(n) && scroll.hasClients) {
          scroll.jumpTo(scroll.position.maxScrollExtent);
        }
      });
    } on BridgeError catch (e) {
      if (!live(n)) return;
      if (e.code == 'STUDIO_NO_MATCHES') {
        setState(() => notice = '所选片段中没有命中内容，本次未调用模型。');
      } else if (e.code.startsWith('CODEX_')) {
        withdraw('未能核对 Codex 检索结果。已清除本次引用，没有改用其他引擎。');
      } else if (e.code == 'CHAT_LIMIT') {
        setState(() => notice = '当前模型的可用上下文不足，请缩短问题或移除附件。');
      } else if (e.code.startsWith('MODEL_') ||
          e.code.startsWith('CHAT_') ||
          e.code.startsWith('ROUTE_')) {
        withdraw('未取得完整回答，已清除本次引用。请检查本机通用模型。');
      } else {
        withdraw();
      }
    } catch (_) {
      if (live(n)) withdraw();
    } finally {
      finish(n);
    }
  }

  void picker(bool show) {
    setState(() {
      adding = show;
      answer = null;
      matches = const [];
      path.clear();
      notice = null;
    });
    top();
  }

  Widget browser() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      TextField(
        key: const ValueKey('attachment-path'),
        controller: path,
        autocorrect: false,
        enableSuggestions: false,
        enabled: !busy,
        decoration: const InputDecoration(
          labelText: '路径或匹配规则',
          hintText: 'README.md 或 src/**/*.rs',
          border: OutlineInputBorder(),
        ),
        onChanged: (_) => setState(() {
          matches = const [];
          notice = null;
        }),
      ),
      Wrap(
        spacing: 8,
        children: [
          OutlinedButton.icon(
            onPressed: busy ? null : browse,
            icon: const Icon(Icons.folder_open_outlined),
            label: const Text('列出文件'),
          ),
          TextButton(
            onPressed: busy || path.text.trim().isEmpty
                ? null
                : () => choose(path.text.trim()),
            child: const Text('预览此文件'),
          ),
          if (files.isNotEmpty)
            TextButton(
              onPressed: busy ? null : () => picker(false),
              child: const Text('返回已选'),
            ),
        ],
      ),
      if (matches.isNotEmpty)
        Text(
          '找到 ${matches.length} 项 · 最多显示 60 项',
          style: Theme.of(context).textTheme.bodySmall,
        ),
      for (final name in matches)
        ListTile(
          title: Text(name),
          dense: true,
          leading: Icon(
            names.contains(name)
                ? Icons.check_circle_outline
                : Icons.description_outlined,
          ),
          enabled: !busy && !names.contains(name),
          onTap: () => choose(name),
        ),
    ],
  );

  Widget sources() {
    return Wrap(
      spacing: 8,
      runSpacing: 6,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        for (final (i, f) in files.indexed)
          InputChip(
            key: ValueKey('source-$i'),
            label: Text(
              '[${i + 1}] ${f.path}',
              overflow: TextOverflow.ellipsis,
            ),
            selected: !adding && focused == i,
            showCheckmark: false,
            onPressed: busy
                ? null
                : () {
                    setState(() {
                      focused = i;
                      adding = false;
                      matches = const [];
                      notice = null;
                    });
                    top();
                  },
            onDeleted: busy ? null : () => remove(f.path),
            deleteButtonTooltipMessage: '移除 ${f.path}',
          ),
        if (!adding && files.length < maximum)
          ActionChip(
            avatar: const Icon(Icons.add, size: 18),
            label: const Text('添加文件'),
            onPressed: busy ? null : () => picker(true),
          ),
      ],
    );
  }

  Widget summary(StudioReferencePlan bundle) {
    final file = files[focused];
    final colors = Theme.of(context).colorScheme;
    final styles = Theme.of(context).textTheme;
    final bytes = utf8.encode(file.text).length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 10),
        Text(file.path, style: styles.titleMedium),
        Text(
          file.truncated
              ? '引用开头 $bytes 字节，原文件 ${file.totalBytes} 字节。'
              : '全文 · ${file.totalBytes} 字节',
          style: styles.bodySmall,
        ),
        ExpansionTile(
          key: ValueKey(file.path),
          tilePadding: EdgeInsets.zero,
          title: const Text('文件版本'),
          children: [SelectableText(file.sha256)],
        ),
        Container(
          constraints: const BoxConstraints(maxHeight: 160),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: colors.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(10),
          ),
          child: SingleChildScrollView(
            primary: false,
            key: ValueKey('excerpt-${file.sha256}'),
            child: SelectableText(
              file.text,
              key: const ValueKey('attachment-text'),
            ),
          ),
        ),
        const SizedBox(height: 14),
        if (widget.gateway.codexPreview) ...[
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            key: const ValueKey('attachment-codex'),
            title: const Text('Codex 只读检索'),
            subtitle: const Text('仅检索已预览的片段。命中的整段文字会交给本机 Codex 和模型，不读取其他文件。'),
            value: codex,
            onChanged: busy
                ? null
                : (value) => setState(() {
                    codex = value;
                    keyword.clear();
                    answer = null;
                    notice = null;
                  }),
          ),
          if (codex) ...[
            TextField(
              key: const ValueKey('attachment-keyword'),
              controller: keyword,
              autocorrect: false,
              enableSuggestions: false,
              enabled: !busy,
              decoration: const InputDecoration(
                labelText: '关键词（区分大小写）',
                border: OutlineInputBorder(),
              ),
              onChanged: (_) => setState(() {
                answer = null;
                notice = null;
              }),
            ),
            const SizedBox(height: 6),
            Text(
              !validTerm
                  ? '请输入最多 128 字节的单行关键词。'
                  : hits.isEmpty
                  ? '预览中没有匹配内容。'
                  : '本次读取 ${hits.map((i) => "[${i + 1}]").join("、")}，共 ${hits.length} 份。',
              key: const ValueKey('attachment-hits'),
            ),
            const SizedBox(height: 12),
          ],
        ],
        TextField(
          key: const ValueKey('attachment-question'),
          controller: question,
          minLines: 2,
          maxLines: 5,
          autocorrect: false,
          enableSuggestions: false,
          enabled: !busy,
          onChanged: (_) => setState(() {
            answer = null;
            notice = null;
          }),
          decoration: InputDecoration(
            labelText: '向本机模型提问 · ${codex ? hits.length : files.length} 份文件',
            border: const OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 10),
        LinearProgressIndicator(
          value: (used / bundle.limitBytes).clamp(0, 1).toDouble(),
          color: over ? colors.error : null,
        ),
        const SizedBox(height: 5),
        Text(
          over
              ? '超出 ${used - bundle.limitBytes} 字节，请缩短问题或移除附件。'
              : '本次输入 $used / ${bundle.limitBytes} 字节 · 含问题和引用格式',
          key: const ValueKey('reference-budget'),
          style: styles.bodySmall?.copyWith(color: over ? colors.error : null),
        ),
        if (answer != null) ...[
          const Divider(height: 24),
          Text('本机回答', style: styles.titleMedium),
          StudioMarkdown(answer!),
          const SizedBox(height: 10),
          Text('本次提供的片段', style: styles.titleSmall),
          for (final (i, f) in files.indexed)
            if (!codex || hits.contains(i))
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  onPressed: () {
                    setState(() => focused = i);
                    top();
                  },
                  icon: const Icon(Icons.description_outlined, size: 16),
                  label: Text('查看 [${i + 1}] ${f.path}'),
                ),
              ),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final bundle = selection;
    return AlertDialog(
      insetPadding: const EdgeInsets.all(18),
      title: Row(
        children: [
          const Expanded(child: Text('引用项目文件')),
          Text(
            '${files.length} / $maximum',
            style: Theme.of(context).textTheme.titleSmall,
          ),
        ],
      ),
      content: SizedBox(
        width: 650,
        child: SingleChildScrollView(
          controller: scroll,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                bundle == null
                    ? '在已授权项目中选择最多 6 份文本或代码。可直接输入相对路径，或点击列出文件。'
                    : codex
                    ? '请核对命中编号和片段内容。本次授权只对当前问题有效。'
                    : '仅将已选片段和本次问题交给本机模型，不保存问答。增减文件后会重新分配片段长度。',
              ),
              const SizedBox(height: 14),
              if (bundle != null) sources(),
              if (adding) ...[
                if (bundle != null) const SizedBox(height: 14),
                browser(),
              ] else if (bundle != null)
                summary(bundle),
              if (busy) ...[
                const SizedBox(height: 10),
                const LinearProgressIndicator(),
                if (asking) const Text('正在核对来源并等待本机回答…'),
              ],
              if (notice != null)
                Padding(
                  padding: const EdgeInsets.only(top: 10),
                  child: Text(notice!),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () {
            setState(reset);
            Navigator.of(context).pop();
          },
          child: Text(busy ? '停止等待并关闭' : '关闭'),
        ),
        if (asking)
          OutlinedButton(
            onPressed: () => withdraw('已取消，已清除本次引用和问题。'),
            child: const Text('取消问答'),
          ),
        if (bundle != null && !busy)
          TextButton(
            onPressed: () => setState(reset),
            child: const Text('清空引用'),
          ),
        if (!adding && bundle != null && !busy)
          FilledButton(
            onPressed: canAsk ? ask : null,
            child: Text(codex ? '批准本次检索并提问' : '仅批准本次本机问答'),
          ),
      ],
    );
  }
}
