import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter/material.dart';

import 'agent_controller.dart' show newLocalRunId;
import 'src/rust/api/host.dart' show BridgeError, HostWorkspaceRef;
import 'thread_commands.dart';

class RunControlsPanel extends StatefulWidget {
  const RunControlsPanel({
    super.key,
    required this.commands,
    required this.scope,
    required this.run,
    required this.phase,
    required this.onReviewed,
    this.knownThread,
  });
  final RunControlCommands commands;
  final HostWorkspaceRef scope;
  final String run, phase;
  final String? knownThread;
  final Future<void> Function() onReviewed;
  @override
  State<RunControlsPanel> createState() => _RunControlsPanelState();
}

class _RunControlsPanelState extends State<RunControlsPanel> {
  String? thread, error, pendingPause;
  bool expanded = false, saving = false, withdrawn = false;
  int revision = 0;
  PauseDecision? pause;
  ModelToolView? view;
  RunLimits? limits;
  Set<String> selected = {};
  ({String id, String expected, Set<String> names})? pendingTools;
  bool get open => {
    'ready',
    'model_pending',
    'tools_pending',
    'awaiting_user',
    'pause_pending',
    'paused',
  }.contains(widget.phase);
  @override
  void initState() {
    super.initState();
    thread = widget.knownThread;
    if (thread == null) {
      locate();
    }
  }

  Future<void> locate() async {
    try {
      final t = await widget.commands.locateThread(widget.scope, widget.run);
      if (mounted && !withdrawn) {
        setState(() => thread = t);
      }
    } on Object {
      return;
    }
  }

  @override
  void didUpdateWidget(covariant RunControlsPanel old) {
    super.didUpdateWidget(old);
    if (thread == null && !withdrawn && widget.knownThread != null) {
      thread = widget.knownThread;
    }
    if (expanded && !saving && old.phase != widget.phase) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          refresh();
        }
      });
    }
  }

  void lost() {
    withdrawn = true;
    thread = null;
    view = null;
    limits = null;
    pause = null;
    selected = {};
    pendingPause = null;
    pendingTools = null;
    revision++;
  }

  void problem(Object e, String fallback) {
    final code = e is BridgeError ? e.code : null;
    if (code == 'HOST_FORBIDDEN') {
      lost();
      return;
    }
    if (code == 'HOST_CONFLICT' || code == 'HOST_RUN_CLOSED') {
      pendingTools = null;
      pendingPause = null;
      error = code == 'HOST_CONFLICT' ? '运行控制已变更，请重新核对。' : '此运行已结束。';
    } else {
      error = fallback;
    }
  }

  Future<void> refresh() async {
    final t = thread;
    if (t == null || withdrawn) {
      return;
    }
    final start = ++revision;
    try {
      final waiting = pendingPause;
      if (waiting != null) {
        final receipt = await widget.commands.pauseStatus(
          widget.scope,
          t,
          widget.run,
          waiting,
        );
        if (receipt.id != waiting) {
          throw const FormatException('Unexpected pause receipt');
        }
        if (!mounted || withdrawn || start != revision) return;
      }
      final current = await widget.commands.activePause(
        widget.scope,
        t,
        widget.run,
      );
      final tools = await widget.commands.toolView(widget.scope, t, widget.run);
      final budget = await widget.commands.runLimits(
        widget.scope,
        t,
        widget.run,
      );
      if (!mounted || withdrawn || start != revision) {
        return;
      }
      setState(() {
        pause = current;
        pendingPause = null;
        String? message;
        final change = pendingTools;
        if (change != null) {
          final version = BigInt.parse(tools.revision);
          final expected = BigInt.parse(change.expected);
          if (version == expected + BigInt.one &&
              setEquals(change.names, tools.tools)) {
            pendingTools = null;
            message = '当前工具及修订号与请求一致。';
          } else if (version > expected) {
            pendingTools = null;
            message = '发现不同的修订，已显示当前工具。未重发。';
          } else {
            message = '原工具修订仍未确认，不会重新提交。';
          }
        }
        if (view?.revision != tools.revision && pendingTools == null) {
          selected = {...tools.tools};
        }
        view = tools;
        limits = budget;
        error = message;
      });
    } on Object catch (e) {
      if (mounted && start == revision) {
        setState(() => problem(e, '未能读取运行控制。'));
      }
    }
  }

  Future<void> changePause({required bool resume}) async {
    final t = thread;
    if (t == null || saving || withdrawn || !open) {
      return;
    }
    if (pendingPause != null || resume && pause?.state != 'paused') {
      return;
    }
    final id = resume ? pause!.id : 'pause-${newLocalRunId()}';
    revision++;
    setState(() {
      saving = true;
      error = null;
      pendingPause = id;
    });
    try {
      final value = await widget.commands.pauseCommand(
        widget.scope,
        t,
        widget.run,
        id,
        resume: resume,
      );
      if (!mounted || withdrawn) {
        return;
      }
      setState(() {
        pause = {'requested', 'paused'}.contains(value.state) ? value : null;
        pendingPause = null;
      });
      // A historical resume receipt cannot release a later pause. Re-read before presenting the current state.
      await refresh();
      if (mounted && !withdrawn) {
        await widget.onReviewed();
      }
    } on Object catch (e) {
      if (mounted && !withdrawn) {
        setState(() => problem(e, '暂停回执尚未确认，请核对运行控制。'));
      }
    } finally {
      if (mounted) {
        setState(() => saving = false);
      }
    }
  }

  Future<void> saveTools() async {
    final t = thread, v = view;
    if (t == null ||
        v == null ||
        pendingTools != null ||
        saving ||
        withdrawn ||
        !open) {
      return;
    }
    final change = (
      id: 'tools-${newLocalRunId()}',
      expected: v.revision,
      names: {...selected},
    );
    revision++;
    setState(() {
      pendingTools = change;
      saving = true;
      error = null;
    });
    try {
      final saved = await widget.commands.setToolView(
        widget.scope,
        t,
        widget.run,
        change.id,
        change.expected,
        change.names,
      );
      if (!mounted || withdrawn) {
        return;
      }
      setState(() {
        view = saved;
        selected = {...saved.tools};
        pendingTools = null;
      });
      await refresh();
    } on Object catch (e) {
      if (mounted && !withdrawn) {
        setState(() => problem(e, '工具修订尚未确认，请核对运行控制。'));
      }
    } finally {
      if (mounted) {
        setState(() => saving = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (thread == null || !thread!.startsWith('thread:') || withdrawn) {
      return const SizedBox.shrink();
    }
    final value = pause, tools = view, budget = limits;
    return ExpansionTile(
      title: const Text('运行控制'),
      onExpansionChanged: (v) {
        expanded = v;
        if (v) {
          refresh();
        }
      },
      children: [
        if (budget != null)
          Text(
            '步骤 ${budget.steps} / ${budget.maxSteps}，模型调用 ${budget.calls} / ${budget.maxCalls}',
          ),
        if (value?.state == 'requested') const Text('暂停已登记，正在等待当前步骤结束。'),
        if (value?.state == 'paused') const Text('宿主已确认暂停。'),
        Wrap(
          children: [
            if (open &&
                pendingPause == null &&
                value == null &&
                !{'paused', 'pause_pending'}.contains(widget.phase))
              TextButton(
                onPressed: saving ? null : () => changePause(resume: false),
                child: const Text('请求暂停'),
              ),
            if (value?.state == 'paused' && pendingPause == null)
              TextButton(
                onPressed: saving ? null : () => changePause(resume: true),
                child: const Text('解除当前暂停'),
              ),
            TextButton(
              onPressed: saving ? null : refresh,
              child: const Text('核对运行控制'),
            ),
          ],
        ),
        if (tools != null && open) ...[
          Text('下一步的读取工具 · 修订 ${tools.revision}'),
          Wrap(
            children: [
              for (final row in readToolNames.entries)
                FilterChip(
                  label: Text(row.value),
                  selected: selected.contains(row.key),
                  onSelected: saving || pendingTools != null
                      ? null
                      : (v) => setState(() {
                          if (v) {
                            selected.add(row.key);
                          } else {
                            selected.remove(row.key);
                          }
                        }),
                ),
            ],
          ),
          TextButton(
            onPressed:
                saving ||
                    pendingTools != null ||
                    setEquals(selected, tools.tools)
                ? null
                : saveTools,
            child: const Text('应用到下一步'),
          ),
        ],
        if (error != null) Text(error!),
      ],
    );
  }
}
