import 'dart:convert';

import 'package:flutter/material.dart';

typedef FilterInput = ({String operation, String input});

class AssistantFilter extends StatefulWidget {
  const AssistantFilter({super.key, required this.goal});
  final String goal;

  @override
  State<AssistantFilter> createState() => _FilterState();
}

class _FilterState extends State<AssistantFilter> {
  static const choices = {
    'lines': '换行数 · wc -l',
    'words': '按空格统计词数 · wc -w',
    'bytes': 'UTF-8 字节数 · wc -c',
    'first': '前 20 行 · head',
    'last': '后 20 行 · tail',
    'sort': '排序并去重 · sort -u',
  };
  late String selected = RegExp('去重|排序|sort').hasMatch(widget.goal)
      ? 'sort'
      : RegExp('字节|wc -c').hasMatch(widget.goal)
      ? 'bytes'
      : RegExp('词数|wc -w').hasMatch(widget.goal)
      ? 'words'
      : RegExp('尾部|后.*行|tail').hasMatch(widget.goal)
      ? 'last'
      : RegExp('开头|前.*行|head').hasMatch(widget.goal)
      ? 'first'
      : 'lines';
  final text = TextEditingController();

  @override
  void dispose() {
    text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final count = utf8.encode(text.text).length;
    final valid = count > 0 && count <= 32768;
    return AlertDialog(
      title: const Text('本机终端 · 文本处理'),
      scrollable: true,
      content: SizedBox(
        width: 480,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            DropdownButton<String>(
              value: selected,
              isExpanded: true,
              items: [
                for (final entry in choices.entries)
                  DropdownMenuItem(value: entry.key, child: Text(entry.value)),
              ],
              onChanged: (id) => setState(() => selected = id!),
            ),
            TextField(
              key: const ValueKey('filter-input'),
              controller: text,
              minLines: 4,
              maxLines: 9,
              autofocus: true,
              decoration: InputDecoration(
                hintText: '粘贴要处理的文本',
                errorText: count > 32768 ? '请将文本缩短至 32 KiB 以内' : null,
              ),
              onChanged: (_) => setState(() {}),
            ),
            const SizedBox(height: 8),
            const Text('文本只通过标准输入交给所选程序，不作为命令执行。关闭后不保存正文。'),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const ValueKey('filter-run'),
          onPressed: valid
              ? () => Navigator.pop(context, (
                  operation: selected,
                  input: text.text,
                ))
              : null,
          child: const Text('运行一次'),
        ),
      ],
    );
  }
}
