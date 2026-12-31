import 'dart:convert';

import 'package:flutter/material.dart';

import '../mission_export.dart';
import 'reader.dart';

/// Editing creates new text. It neither mutates a source nor turns edited
/// assertions into a ResearchNote that could be counted as original evidence.
class DocumentEditor extends StatefulWidget {
  const DocumentEditor({
    super.key,
    this.source,
    this.initialText,
    required this.current,
    required this.verify,
  });
  final ReadingPage? source;
  final String? initialText;
  final bool Function() current;
  final Future<bool> Function() verify;
  @override
  State<DocumentEditor> createState() => _Editor();
}

class _Editor extends State<DocumentEditor> {
  late final text = TextEditingController(
    text: widget.source?.blocks.join('\n') ?? widget.initialText ?? '',
  );
  bool saving = false;
  String? message;
  final uncertain = <(String, String)>{};

  @override
  void dispose() {
    text.dispose();
    super.dispose();
  }

  Future<void> save(String ext) async {
    if (saving || !widget.current()) return;
    final input = text.text;
    if (uncertain.contains((ext, input))) {
      setState(() => message = '上次写入结果未确认，请先核对原文件。');
      return;
    }
    setState(() {
      saving = true;
      message = null;
    });
    bool current() => mounted && widget.current() && input == text.text;
    try {
      final result = await FinalExport.saveDocumentCopy(
        text: input,
        extension: ext,
        current: current,
        verified: widget.verify,
      );
      if (!mounted || !current()) return;
      switch (result) {
        case FinalExport.saved:
          Navigator.pop(context, true);
        case FinalExport.unknown:
          uncertain.add((ext, input));
          message = '保存结果未确认，请核对文件。不会自动重试。';
        case FinalExport.stale:
          message = '资料授权已发生变化，未提交写入。';
        case FinalExport.cancelled:
          message = '已取消保存，仍可编辑。';
      }
    } on FormatException catch (e) {
      message = e.message;
    } catch (_) {
      message = '无法确认保存状态，请核对所选位置。';
      uncertain.add((ext, input));
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final lines = text.text.split('\n');
    final titles = lines
        .where(
          (s) => s.startsWith('# ') && s.length <= 142 && s.trim().length > 1,
        )
        .length;
    final size = utf8.encode(text.text).length;
    final locked =
        saving ||
        size > 16384 ||
        lines.length > 1200 ||
        titles > 40 ||
        text.text.trim().isEmpty;
    return PopScope(
      canPop: !saving,
      child: AlertDialog(
        title: Text(
          widget.source == null ? '新建文档' : '编辑文字副本 · ${widget.source!.name}',
        ),
        content: SizedBox(
          width: 640,
          height: 380,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text('只保存文字到新文件，不保留原版式、图片或批注。关闭或离开应用会清除草稿。'),
              const Text('用「# 」开头标记标题，限 140 字。两个及以上标题会生成 Word 静态目录。'),
              const SizedBox(height: 10),
              Expanded(
                child: TextField(
                  key: const ValueKey('document-draft'),
                  controller: text,
                  expands: true,
                  maxLines: null,
                  minLines: null,
                  readOnly: saving,
                  textAlignVertical: TextAlignVertical.top,
                  decoration: const InputDecoration(
                    border: OutlineInputBorder(),
                  ),
                  onChanged: (_) => setState(() => message = null),
                ),
              ),
              Text(
                '$size / 16384 字节 · ${lines.length} / 1200 行 · $titles / 40 个标题',
              ),
              if (message != null) Text(message!),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: saving ? null : () => Navigator.pop(context, false),
            child: const Text('放弃草稿'),
          ),
          for (final ext in ['docx', 'pdf'])
            FilledButton(
              onPressed: locked ? null : () => save(ext),
              child: Text(ext == 'docx' ? '另存 Word' : '另存 PDF'),
            ),
        ],
      ),
    );
  }
}
