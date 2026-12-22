import 'dart:math';

import 'package:flutter/material.dart';

import 'agent_controller.dart';
import 'run_phase.dart';
import 'checkpoint_history_panel.dart';
import 'checkpoint_fork_panel.dart';
import 'src/rust/api/host.dart' as api;

class RunCheckpointPanel extends StatefulWidget {
  const RunCheckpointPanel({
    super.key,
    required this.controller,
    required this.run,
  });
  final AgentController controller;
  final api.AgentRunView run;
  @override
  State<RunCheckpointPanel> createState() => _RunCheckpointPanelState();
}

class _RunCheckpointPanelState extends State<RunCheckpointPanel> {
  api.RunCheckpointView? _head;
  bool _loaded = false, _working = false, _open = false;
  String? _message, _request, _parent, _revision;
  int _epoch = 0;
  CheckpointAgentCommands get _commands =>
      widget.controller.commands as CheckpointAgentCommands;

  @override
  void didUpdateWidget(covariant RunCheckpointPanel old) {
    super.didUpdateWidget(old);
    if (old.run.runId != widget.run.runId ||
        old.run.revision != widget.run.revision ||
        old.controller != widget.controller) {
      _epoch++;
      _loaded = false;
      _working = false;
      _head = null;
      _message = null;
      if (old.controller != widget.controller ||
          old.run.runId != widget.run.runId) {
        _request = null;
        _parent = null;
        _revision = null;
      }
    }
  }

  bool _live(int epoch) => mounted && _open && epoch == _epoch;
  Future<void> _inspect() async {
    if (_working || widget.controller.busy || widget.controller.cancelling) {
      return;
    }
    final epoch = ++_epoch;
    setState(() {
      _working = true;
      _loaded = false;
      _head = null;
      _message = null;
    });
    try {
      final head = await _commands.inspectCheckpoint(widget.run.runId);
      if (_live(epoch)) {
        setState(() {
          _head = head;
          _loaded = true;
          if (head != null &&
              head.checkpointId == _request &&
              head.parentCheckpointId == _parent) {
            _request = null;
            _parent = null;
            _revision = null;
          }
        });
      }
    } catch (e) {
      if (_live(epoch)) setState(() => _message = describeAgentError(e));
    } finally {
      if (_live(epoch)) setState(() => _working = false);
    }
  }

  Future<void> _save() async {
    if (_working ||
        (!_loaded && _request == null) ||
        widget.controller.busy ||
        widget.controller.cancelling) {
      return;
    }
    if (_request == null) {
      final random = Random.secure();
      _request = List.generate(
        16,
        (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
      ).join();
      _parent = _head?.checkpointId;
      _revision = widget.run.revision;
    }
    final epoch = ++_epoch;
    setState(() {
      _working = true;
      _message = null;
    });
    try {
      final returned = await _commands.saveCheckpoint(
        widget.run.runId,
        _request!,
        _parent,
        _revision!,
      );
      if (_live(epoch)) {
        setState(() {
          _loaded = true;
          _head = returned;
          _request = null;
          _parent = null;
          _revision = null;
        });
      }
    } catch (e) {
      if (_live(epoch)) {
        setState(() {
          _message = describeAgentError(e);
          _head = null;
          if (e is api.BridgeError &&
              e.code != 'CHECKPOINT_STORAGE_UNAVAILABLE') {
            _loaded = false;
            _request = null;
            _parent = null;
            _revision = null;
          }
        });
      }
    } finally {
      if (_live(epoch)) setState(() => _working = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final head = _head,
        disabled =
            _working || widget.controller.busy || widget.controller.cancelling;
    return ExpansionTile(
      title: const Text('运行检查点'),
      onExpansionChanged: (value) {
        _open = value;
        if (value) {
          _inspect();
        } else {
          _epoch++;
          setState(() {
            _head = null;
            _message = null;
            _loaded = false;
            _working = false;
          });
        }
      },
      children: [
        if (_working) const LinearProgressIndicator(),
        if (_loaded && head == null && _request == null)
          const Text('此会话还没有保存检查点。'),
        if (head != null) ...[
          SelectableText('检查点 ${head.checkpointId}'),
          if (head.parentCheckpointId case final parent?)
            SelectableText('父检查点 $parent'),
          Text(
            '第 ${head.depth} 个检查点 · 事件水位 ${head.eventWatermark} · ${phaseLabel(head.phase)}',
          ),
          Text(
            '需批准操作 ${head.pendingApprovals} 项，已有批准记录 ${head.recordedApprovals} 项',
          ),
          if (head.pendingQuestion) const Text('此处正在等待用户答复。'),
          if (head.resumeStatus == 'stale' || head.resumeStatus == 'superseded')
            const Text('当前运行已经变化。'),
          if (head.resumeStatus == 'unresolved') const Text('须先核对原操作的结果。'),
        ],
        if (_message case final message?) Text(message),
        Wrap(
          children: [
            TextButton(
              onPressed: disabled ? null : _inspect,
              child: const Text('重新核对检查点'),
            ),
            if (_request != null ||
                (_loaded && (head == null || head.resumeStatus == 'stale')))
              TextButton(
                onPressed: disabled ? null : _save,
                child: Text(_request != null ? '核对原保存请求' : '保存当前检查点'),
              ),
            if (head != null && widget.controller.canResumeCheckpoint(head))
              TextButton(
                onPressed: disabled
                    ? null
                    : () =>
                          widget.controller.advanceFromReviewedCheckpoint(head),
                child: const Text('从此检查点推进一步'),
              ),
          ],
        ),
        if (_request != null) SelectableText('待核对的保存编号 $_request'),
        if (_open &&
            widget.controller.commands is ForkRunCommands &&
            widget.controller.commands is CheckpointHistoryCommands)
          CheckpointForkPanel(
            key: ValueKey(widget.run.runId),
            controller: widget.controller,
            run: widget.run,
            disabled: disabled,
          ),
        if (_open && widget.controller.commands is CheckpointHistoryCommands)
          CheckpointHistoryPanel(
            commands: widget.controller.commands as CheckpointHistoryCommands,
            runId: widget.run.runId,
            revision: widget.run.revision,
            disabled: disabled,
          ),
      ],
    );
  }
}
