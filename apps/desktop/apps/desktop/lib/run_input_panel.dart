import 'dart:convert';

import 'package:flutter/material.dart';

import 'agent_controller.dart' show newLocalRunId;
import 'src/rust/api/host.dart' show BridgeError, HostWorkspaceRef;
import 'thread_commands.dart';

class RunInputPanel extends StatefulWidget {
  const RunInputPanel({
    super.key,
    required this.commands,
    required this.scope,
    required this.run,
    required this.phase,
    this.knownThread,
  });
  final RunInputCommands commands;
  final HostWorkspaceRef scope;
  final String run;
  final String phase;
  final String? knownThread;
  @override
  State<RunInputPanel> createState() => _RunInputPanelState();
}

class _RunInputPanelState extends State<RunInputPanel> {
  final editor = TextEditingController();
  String? thread, error, before;
  bool expanded = false, reading = false, sending = false;
  int generation = 0;
  bool authorityLost = false;
  void clearAuthority() {
    authorityLost = true;
    generation++;
    reading = false;
    uncertain = null;
    editor.clear();
    receipts = [];
    before = null;
    thread = null;
  }

  String? uncertain;
  List<RunInputReceipt> receipts = [];
  bool get active => {
    'ready',
    'paused',
    'pause_pending',
    'model_pending',
    'tools_pending',
    'awaiting_user',
  }.contains(widget.phase);
  @override
  void initState() {
    super.initState();
    thread = widget.knownThread;
    if (thread == null) {
      resolve();
    }
  }

  Future<void> resolve() async {
    try {
      final located = await widget.commands.locateThread(
        widget.scope,
        widget.run,
      );
      if (mounted) {
        setState(() => thread = located);
      }
    } on Object {
      if (mounted) {
        setState(() => thread = null);
      }
    }
  }

  @override
  void didUpdateWidget(covariant RunInputPanel old) {
    super.didUpdateWidget(old);
    if (widget.phase != old.phase && expanded && !active) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          refresh();
        }
      });
    }
  }

  @override
  void dispose() {
    editor.dispose();
    super.dispose();
  }

  String label(String state) => switch (state) {
    'queued' => '已排队',
    'applied' => '已进入模型步骤',
    'discarded' => '已丢弃',
    _ => '状态未知',
  };
  Future<void> refresh({bool older = false}) async {
    final t = thread;
    if (t == null || sending || reading || (older && before == null)) {
      return;
    }
    final version = ++generation;
    setState(() {
      reading = true;
      error = null;
    });
    try {
      final page = await widget.commands.inputHistory(
        widget.scope,
        t,
        widget.run,
        before: older ? before : null,
      );
      if (!mounted || version != generation) {
        return;
      }
      setState(() {
        receipts = older ? [...receipts, ...page.receipts] : page.receipts;
        before = page.before;
        if (uncertain != null && receipts.any((r) => r.id == uncertain)) {
          uncertain = null;
          editor.clear();
        }
      });
    } on Object catch (e) {
      if (mounted && version == generation) {
        setState(() {
          if (e is BridgeError && e.code == "HOST_FORBIDDEN") {
            clearAuthority();
          }
          error = '未能读取指令回执。';
        });
      }
    } finally {
      if (mounted && version == generation) {
        setState(() => reading = false);
      }
    }
  }

  Future<void> submit() async {
    final t = thread;
    final pending = uncertain;
    if (sending || t == null || (!active && pending == null)) return;
    final text = editor.text;
    if (pending == null &&
        (text.trim().isEmpty || utf8.encode(text).length > 8192)) {
      setState(() => error = '请输入 1 至 8192 个 UTF-8 字节。');
      return;
    }
    final id = pending ?? 'input-${newLocalRunId()}';
    setState(() {
      generation++;
      reading = false;
      uncertain = id;
      sending = true;
      error = null;
    });
    try {
      final r = pending == null
          ? await widget.commands.queueInput(
              widget.scope,
              t,
              widget.run,
              id,
              text,
            )
          : await widget.commands.inputStatus(widget.scope, t, widget.run, id);
      if (r.id != id) {
        throw const FormatException('Unexpected input receipt');
      }
      if (!mounted || authorityLost) {
        return;
      }
      setState(() {
        // A stale history page must not overwrite a more recent submission.
        generation++;
        reading = false;
        receipts = [r, ...receipts.where((old) => old.id != r.id)];
        uncertain = null;
        editor.clear();
      });
    } on Object catch (e) {
      if (!mounted || authorityLost) {
        return;
      }
      final code = e is BridgeError ? e.code : null;
      setState(() {
        if (code == 'HOST_FORBIDDEN' ||
            pending == null &&
                {
                  'HOST_QUEUE_FULL',
                  'HOST_RUN_CLOSED',
                  'HOST_FORBIDDEN',
                  'HOST_INVALID_REQUEST',
                  'HOST_CONFLICT',
                }.contains(code)) {
          uncertain = null;
          if (code == 'HOST_FORBIDDEN') {
            clearAuthority();
          }
        }
        error = switch (code) {
          'HOST_QUEUE_FULL' => '指令队列已满。',
          'HOST_RUN_CLOSED' => '此运行已停止。',
          'HOST_FORBIDDEN' => '工作区授权已失效。',
          'HOST_INVALID_REQUEST' => '指令格式不正确。',
          'HOST_CONFLICT' => '该指令编号已用于其他内容。',
          _ => '回执尚未确认，请查询原指令。不会重新提交。',
        };
      });
    } finally {
      if (mounted) {
        setState(() => sending = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (thread == null || !thread!.startsWith('thread:')) {
      return const SizedBox.shrink();
    }
    return ExpansionTile(
      title: Text(active ? '追加运行指令' : '运行指令回执'),
      onExpansionChanged: (open) {
        setState(() => expanded = open);
        if (open) {
          refresh();
        }
      },
      children: [
        if (active)
          TextField(
            controller: editor,
            readOnly: sending || uncertain != null,
            decoration: const InputDecoration(labelText: '下一步指令'),
          ),
        if (active || uncertain != null)
          TextButton(
            onPressed: sending ? null : submit,
            child: Text(uncertain == null ? '加入队列' : '查询原指令'),
          ),
        if (error != null) Text(error!),
        for (final r in receipts)
          ListTile(title: Text(label(r.state)), subtitle: SelectableText(r.id)),
        Wrap(
          children: [
            TextButton(
              onPressed: reading ? null : () => refresh(),
              child: const Text('刷新指令回执'),
            ),
            if (before != null)
              TextButton(
                onPressed: reading ? null : () => refresh(older: true),
                child: const Text('较早指令'),
              ),
          ],
        ),
      ],
    );
  }
}
