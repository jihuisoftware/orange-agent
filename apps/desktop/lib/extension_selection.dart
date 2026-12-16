import 'dart:convert';

import 'package:flutter/material.dart';

/// The user selects a contiguous range from the exact source shown here.
/// Formatting JSON for display would change the bytes approved in Rust.
class ExtensionSelection extends StatefulWidget {
  const ExtensionSelection({
    super.key,
    required this.source,
    required this.busy,
    required this.preview,
  });
  final String source;
  final bool busy;
  final void Function(String destination, String task, String excerpt) preview;
  @override
  State<ExtensionSelection> createState() => _SelectionState();
}

class _SelectionState extends State<ExtensionSelection> {
  late final raw = TextEditingController(text: widget.source);
  final task = TextEditingController();
  String excerpt = '';
  @override
  void initState() {
    super.initState();
    raw.addListener(select);
  }

  void select() {
    final range = raw.selection;
    if (!mounted ||
        !range.isValid ||
        range.isCollapsed ||
        range.end > widget.source.length) {
      return;
    }
    final selection = range.textInside(widget.source);
    if (selection != excerpt) setState(() => excerpt = selection);
  }

  @override
  void dispose() {
    raw.removeListener(select);
    raw.dispose();
    task.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final bytes = utf8.encode(excerpt).length;
    final request = utf8.encode(task.text.trim()).length;
    final allowed =
        !widget.busy &&
        excerpt.trim().isNotEmpty &&
        bytes <= 2048 &&
        request > 0 &&
        request <= 512;
    return ExpansionTile(
      key: const ValueKey('extension-compute'),
      title: const Text('用算力处理选段'),
      subtitle: const Text('手动选择文字，预览不会上传。市场下单需先在本页顶部登录。'),
      tilePadding: EdgeInsets.zero,
      children: [
        TextField(
          key: const ValueKey('compute-source'),
          controller: raw,
          readOnly: true,
          minLines: 2,
          maxLines: 6,
          decoration: const InputDecoration(labelText: '原文 · 拖动选择需要的片段'),
        ),
        Wrap(
          spacing: 8,
          children: [
            TextButton(
              key: const ValueKey('compute-all'),
              onPressed: widget.busy || utf8.encode(widget.source).length > 2048
                  ? null
                  : () {
                      raw.selection = TextSelection(
                        baseOffset: 0,
                        extentOffset: widget.source.length,
                      );
                    },
              child: const Text('选择全文'),
            ),
            TextButton(
              onPressed: excerpt.isEmpty
                  ? null
                  : () {
                      raw.selection = const TextSelection.collapsed(offset: 0);
                      setState(() => excerpt = '');
                    },
              child: const Text('清空选段'),
            ),
          ],
        ),
        Text('已选 $bytes / 2048 字节'),
        if (excerpt.isNotEmpty)
          SelectableText(excerpt, key: const ValueKey('compute-excerpt')),
        TextField(
          key: const ValueKey('compute-task'),
          controller: task,
          enabled: !widget.busy,
          minLines: 1,
          maxLines: 3,
          enableSuggestions: false,
          autocorrect: false,
          enableIMEPersonalizedLearning: false,
          onChanged: (_) => setState(() {}),
          decoration: InputDecoration(
            labelText: '本次要求',
            hintText: '例如，按优先级整理选中的待办',
            counterText: '$request / 512 字节',
          ),
        ),
        const Text('请勿发送密钥或私人资料。仅使用本次要求、隔离提示和选段，不附带工具参数、附件、历史或账户凭据。'),
        Wrap(
          spacing: 8,
          runSpacing: 6,
          children: [
            OutlinedButton(
              key: const ValueKey('compute-pool'),
              onPressed: allowed
                  ? () => widget.preview('pool', task.text, excerpt)
                  : null,
              child: const Text('预览 · 自有设备'),
            ),
            OutlinedButton(
              key: const ValueKey('compute-market'),
              onPressed: allowed
                  ? () => widget.preview('market', task.text, excerpt)
                  : null,
              child: const Text('预览 · 测试积分市场'),
            ),
          ],
        ),
        const SizedBox(height: 8),
      ],
    );
  }
}
