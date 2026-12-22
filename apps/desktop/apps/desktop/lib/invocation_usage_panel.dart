import 'package:flutter/material.dart';

import 'invocation_usage.dart';
import 'src/rust/api/host.dart' as api;

class InvocationUsagePanel extends StatefulWidget {
  const InvocationUsagePanel({
    super.key,
    required this.commands,
    required this.scope,
    required this.run,
  });
  final InvocationUsageCommands commands;
  final api.HostWorkspaceRef scope;
  final String run;
  @override
  State<InvocationUsagePanel> createState() => _InvocationUsagePanelState();
}

class _InvocationUsagePanelState extends State<InvocationUsagePanel> {
  int generation = 0;
  bool busy = false;
  InvocationPage? page;
  InvocationUsage? detail;
  String? thread;
  String? notice;

  void clear() {
    generation++;
    busy = false;
    thread = null;
    page = null;
    detail = null;
    notice = null;
  }

  Future<void> readPage([UsageCursor? cursor]) async {
    setState(() {
      clear();
      busy = true;
    });
    final generationAtStart = generation;
    try {
      final found = await widget.commands.locateThread(
        widget.scope,
        widget.run,
      );
      if (!mounted || generationAtStart != generation) return;
      final next = await widget.commands.invocationPage(
        widget.scope,
        found,
        widget.run,
        cursor,
      );
      if (!mounted || generationAtStart != generation) return;
      setState(() {
        thread = found;
        page = next;
        busy = false;
      });
    } on Object {
      if (mounted && generationAtStart == generation) {
        setState(() {
          clear();
          notice = '无法读取此工作区的调用记录。';
        });
      }
    }
  }

  Future<void> readUsage(String id) async {
    final found = thread;
    if (found == null) return;
    final generationAtStart = ++generation;
    setState(() {
      detail = null;
      notice = null;
      busy = true;
    });
    try {
      final data = await widget.commands.invocationUsage(
        widget.scope,
        found,
        widget.run,
        id,
      );
      if (mounted && generationAtStart == generation) {
        setState(() {
          detail = data;
          busy = false;
        });
      }
    } on api.BridgeError catch (error) {
      if (!mounted || generationAtStart != generation) return;
      if (error.code == 'HOST_UNSUPPORTED_VERSION') {
        setState(() {
          busy = false;
          notice = '此历史调用没有可读取的计量记录。';
        });
      } else {
        setState(() {
          clear();
          notice = '调用记录当前不可访问。';
        });
      }
    } on Object {
      if (mounted && generationAtStart == generation) {
        setState(() {
          clear();
          notice = '无法核对调用计量记录。';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final usage = detail;
    return ExpansionTile(
      title: const Text('模型调用用量'),
      onExpansionChanged: (open) {
        if (open) {
          readPage();
        } else {
          setState(clear);
        }
      },
      children: [
        if (busy) const LinearProgressIndicator(),
        if (notice != null) Text(notice!),
        if (page case final p?) ...[
          if (p.ids.isEmpty) const Text('此页没有带编号的模型调用。'),
          if (p.historical > 0) Text('此页有 ${p.historical} 条历史调用缺少编号。'),
          for (final id in p.ids)
            TextButton(
              onPressed: busy ? null : () => readUsage(id),
              child: Text(id),
            ),
          if (p.next != null)
            TextButton(
              onPressed: busy ? null : () => readPage(p.next),
              child: const Text('下一页调用事件'),
            ),
        ],
        if (usage != null)
          ListTile(
            title: Text(purposeLabels[usage.purpose]!),
            subtitle: Text(
              [
                usage.basis == 'private_local' ? '本地模型' : '运行时未定价',
                '根运行 ${usage.root} · 尝试 ${usage.attempt} · 分段 ${usage.segment}',
                if (usage.factId != null) '用量记录 ${usage.factId}',
                if (usage.input != null)
                  '输入 ${usage.input} tokens · 输出 ${usage.output} tokens'
                else
                  '暂无已提交用量',
              ].join('\n'),
            ),
          ),
        TextButton(
          onPressed: busy ? null : () => readPage(),
          child: const Text('刷新调用记录'),
        ),
      ],
    );
  }
}
