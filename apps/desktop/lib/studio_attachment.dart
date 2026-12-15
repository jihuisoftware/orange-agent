import 'dart:async';

import 'package:flutter/material.dart';

import 'chat_gateway.dart';
import 'src/rust/api/host.dart';
import 'src/rust/api/studio.dart';
import 'studio_markdown.dart';

/// No implicit scan, no remote transport, no draft persistence. A fresh check
/// is required both before generation and before publishing the answer.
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
  final path = TextEditingController();
  final question = TextEditingController();
  final scroll = ScrollController();
  List<String> matches = const [];
  StudioAttachment? current;
  Timer? timer;
  String? answer, notice, request;
  int generation = 0;
  bool busy = false;
  bool live(int n) => mounted && n == generation;
  String get handle => widget.gateway.handle;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    reset();
    path.dispose();
    question.dispose();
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

  Future<void> cancel(String id) async {
    try {
      await widget.gateway.cancelLocal(id);
    } catch (_) {
      // No response from a dismissed dialog can be displayed or stored.
    }
  }

  void reset() {
    ++generation;
    if (request case final id?) unawaited(cancel(id));
    request = null;
    timer?.cancel();
    matches = const [];
    current = null;
    answer = null;
    notice = null;
    busy = false;
    path.clear();
    question.clear();
  }

  void expired() {
    setState(() {
      reset();
      notice = '文件内容或访问权限已变化。请重新选择文件。';
    });
  }

  Future<StudioAttachment> read(String name) => studioAttachment(
    handle: handle,
    projectId: widget.projectId,
    scope: widget.scope,
    path: name,
  );
  void monitor(int n, StudioAttachment file) {
    timer?.cancel();
    timer = Timer(const Duration(seconds: 2), () async {
      if (!live(n)) return;
      try {
        final refreshed = await read(file.path);
        if (!live(n)) return;
        if (refreshed != file) {
          expired();
          return;
        }
        monitor(n, file);
      } catch (_) {
        if (live(n)) expired();
      }
    });
  }

  Future<void> browse() async {
    if (busy) return;
    final n = ++generation;
    setState(() {
      busy = true;
      matches = const [];
      notice = null;
    });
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
          notice = rows.isEmpty
              ? '未找到可预览文件，可以输入具体的相对路径。'
              : '仅显示部分文本文件，最多 60 项。';
        });
      }
    } catch (_) {
      if (live(n)) setState(() => notice = '无法列出文件，请核对目录授权或匹配规则。');
    } finally {
      if (live(n)) setState(() => busy = false);
    }
  }

  Future<void> choose(String name) async {
    if (busy || name.isEmpty) return;
    final n = ++generation;
    setState(() {
      busy = true;
      notice = null;
    });
    try {
      final file = await read(name);
      if (!live(n)) return;
      setState(() {
        matches = const [];
        current = file;
      });
      monitor(n, file);
      if (scroll.hasClients) scroll.jumpTo(0);
    } catch (_) {
      if (live(n)) setState(() => notice = '文件不可用。仅支持授权目录内的非空 UTF-8 文本或代码。');
    } finally {
      if (live(n)) setState(() => busy = false);
    }
  }

  Future<void> ask() async {
    final file = current;
    final text = question.text.trim();
    if (busy || file == null || text.isEmpty) return;
    timer?.cancel();
    final n = ++generation;
    setState(() {
      busy = true;
      notice = null;
      answer = null;
    });
    try {
      final model = await widget.gateway.localModel();
      if (!live(n)) return;
      final id = await widget.gateway.prepareLocal();
      if (!live(n)) {
        await cancel(id);
        return;
      }
      request = id;
      final output = await askStudioAttachment(
        handle: handle,
        projectId: widget.projectId,
        scope: widget.scope,
        attachment: file,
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
      if (e.code.startsWith('MODEL_') || e.code.startsWith('CHAT_')) {
        setState(
          () => notice = e.code == 'CHAT_LIMIT'
              ? '问题和文件合计过长，请缩短问题或换一个文件。'
              : '未取得完整回答，请检查本机通用模型。',
        );
      } else {
        expired();
      }
    } catch (_) {
      if (live(n)) expired();
    } finally {
      if (live(n)) {
        setState(() {
          busy = false;
          request = null;
        });
        monitor(n, file);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final file = current;
    return AlertDialog(
      insetPadding: const EdgeInsets.all(18),
      title: const Text('引用项目文件'),
      content: SizedBox(
        width: 620,
        child: SingleChildScrollView(
          controller: scroll,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                file == null
                    ? '输入相对路径预览，或点击列出文件。只会查看已授权项目。'
                    : '只把下方片段和本次问题交给本机模型。不会传送其他会话内容，也不会保存本次问答。',
              ),
              const SizedBox(height: 14),
              if (file == null) ...[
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
                  ],
                ),
                for (final name in matches)
                  ListTile(
                    title: Text(name),
                    dense: true,
                    leading: const Icon(Icons.description_outlined),
                    onTap: busy ? null : () => choose(name),
                  ),
              ] else ...[
                SelectableText(
                  file.path,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                Text(
                  file.truncated
                      ? '仅引用开头最多 1800 字节，原文件 ${file.totalBytes} 字节。'
                      : '全文 · ${file.totalBytes} 字节',
                ),
                ExpansionTile(
                  title: const Text('文件版本'),
                  children: [SelectableText(file.sha256)],
                ),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: Theme.of(context)
                        .colorScheme
                        .surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: SelectableText(
                    file.text,
                    key: const ValueKey('attachment-text'),
                  ),
                ),
                const SizedBox(height: 12),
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
                  decoration: const InputDecoration(
                    labelText: '只针对这份文件提问',
                    border: OutlineInputBorder(),
                  ),
                ),
                if (answer != null) ...[
                  const Divider(),
                  StudioMarkdown(answer!),
                ],
              ],
              if (busy) const LinearProgressIndicator(),
              if (notice != null) Text(notice!),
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
        if (file != null && !busy)
          TextButton(
            onPressed: () => setState(reset),
            child: const Text('换文件'),
          ),
        if (file != null && !busy)
          FilledButton(
            onPressed: question.text.trim().isEmpty ? null : ask,
            child: const Text('仅批准本次本机问答'),
          ),
      ],
    );
  }
}
