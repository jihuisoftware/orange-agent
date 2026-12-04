import 'dart:convert';

import 'package:flutter/material.dart';

class OrderedQuoteDialog extends StatefulWidget {
  const OrderedQuoteDialog({super.key});

  @override
  State<OrderedQuoteDialog> createState() => _OrderedQuoteDialogState();
}

class _OrderedQuoteDialogState extends State<OrderedQuoteDialog> {
  String raw = '';
  @override
  Widget build(BuildContext context) {
    final paths = raw
        .split(RegExp(r'\r?\n'))
        .where((p) => p.isNotEmpty)
        .toList();
    final invalid =
        paths.length > 4 ||
        paths.toSet().length != paths.length ||
        paths.any(
          (p) =>
              utf8.encode(p).length > 4096 ||
              p.contains('\\') ||
              p
                  .split('/')
                  .any((part) => part.isEmpty || part == '.' || part == '..'),
        );
    return AlertDialog(
      title: const Text('按顺序引用工作区文件'),
      content: TextField(
        autofocus: true,
        minLines: 2,
        maxLines: 4,
        maxLength: 16387,
        onChanged: (text) => setState(() => raw = text),
        decoration: InputDecoration(
          labelText: '文件相对路径，每行一个',
          helperText: '可选择 1 至 4 个文件，每次读取都需要批准。',
          errorText: invalid ? '请输入互不重复的工作区相对路径。' : null,
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: paths.isEmpty || invalid
              ? null
              : () => Navigator.pop(context, paths),
          child: const Text('开始引用'),
        ),
      ],
    );
  }
}
