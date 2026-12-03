import 'package:flutter/material.dart';

import 'agent_controller.dart';
import 'src/rust/api/host.dart' as api;

class CheckpointForkPanel extends StatefulWidget {
  const CheckpointForkPanel({
    super.key,
    required this.controller,
    required this.run,
    required this.disabled,
  });
  final AgentController controller;
  final api.AgentRunView run;
  final bool disabled;
  @override
  State<CheckpointForkPanel> createState() => _CheckpointForkPanelState();
}

class _CheckpointForkPanelState extends State<CheckpointForkPanel> {
  final _source = TextEditingController(),
      _instruction = TextEditingController();
  final _steps = TextEditingController(text: '4'),
      _calls = TextEditingController(text: '3');
  api.ForkRunRequest? _review;
  api.ForkFamilyView? _family;
  String? _child, _error;
  bool _busy = false, _submitted = false;
  int _epoch = 0;

  void _restorePending() {
    _family = null;
    _review = widget.controller.pendingFork(widget.run.runId);
    final request = _review;
    _submitted = request != null;
    _source.text = request?.sourceCheckpointId ?? '';
    _instruction.text = request?.instruction ?? '';
    _steps.text = (request?.maxSteps ?? 4).toString();
    _calls.text = (request?.maxInvocations ?? 3).toString();
  }

  @override
  void initState() {
    super.initState();
    _restorePending();
  }

  @override
  void dispose() {
    for (final field in [_source, _instruction, _steps, _calls]) {
      field.dispose();
    }
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant CheckpointForkPanel old) {
    super.didUpdateWidget(old);
    if (old.run.runId != widget.run.runId ||
        old.controller != widget.controller) {
      _epoch++;
      _busy = false;
      _submitted = false;
      _family = null;
      _review = null;
      _error = null;
      _child = null;
      _restorePending();
    } else if (old.run.revision != widget.run.revision && !_submitted) {
      _epoch++;
      _busy = false;
      _family = null;
      _review = null;
      _error = null;
    }
  }

  bool _live(int epoch) => mounted && epoch == _epoch;
  void _edited(String _) => setState(() {
    _review = null;
    _error = null;
  });
  Future<void> _inspect() async {
    if (_busy || widget.disabled || _submitted) return;
    final steps = int.tryParse(_steps.text), calls = int.tryParse(_calls.text);
    if (steps == null ||
        steps < 1 ||
        steps > 50 ||
        calls == null ||
        calls < 1 ||
        calls > 100 ||
        _instruction.text.trim().isEmpty) {
      setState(() => _error = '请填写新指令，步数为 1 至 50，模型调用次数为 1 至 100。');
      return;
    }
    final epoch = ++_epoch, run = widget.run.runId;
    setState(() {
      _busy = true;
      _error = null;
      _family = null;
      _review = null;
    });
    try {
      final transport = widget.controller.commands;
      final head = await (transport as CheckpointAgentCommands)
          .inspectCheckpoint(run);
      if (!_live(epoch)) return;
      if (head == null || head.runId != run) {
        setState(() => _error = '请先保存并核对父会话的检查点。');
        return;
      }
      final id = _source.text.trim().isEmpty
          ? head.checkpointId
          : _source.text.trim();
      final match = await (transport as CheckpointHistoryCommands)
          .readCheckpointReceipt(run, id);
      if (!_live(epoch)) return;
      if (match == null || match.runId != run || match.checkpointId != id) {
        setState(() => _error = '此会话没有对应的来源检查点。');
        return;
      }
      final family = await (transport as ForkRunCommands).inspectFamily(run);
      if (!_live(epoch)) return;
      if (family.runId != run) throw StateError('Unexpected family receipt');
      final reason = family.quarantined
          ? '旧会话树已隔离，无法继续分配子会话。'
          : family.depth >= family.maximumDepth
          ? '此会话已达到分叉深度上限。'
          : family.children >= family.maximumChildren
          ? '这棵会话树已达到累计子会话上限。'
          : family.occupied >= family.maximumOccupied
          ? '子会话名额已全部占用，请核对运行中和结果未知的会话。'
          : steps > family.remainingSteps || calls > family.remainingInvocations
          ? '所选额度超过父会话剩余可分配额度。'
          : null;
      setState(() {
        _family = family;
        _error = reason;
      });
      if (reason != null) return;
      setState(
        () => _review = api.ForkRunRequest(
          parentRunId: run,
          sourceCheckpointId: id,
          reviewedHeadId: head.checkpointId,
          childRunId: newLocalRunId(),
          instruction: _instruction.text,
          maxSteps: steps,
          maxInvocations: calls,
        ),
      );
    } catch (e) {
      if (_live(epoch)) {
        setState(() => _error = describeAgentError(e));
      }
    } finally {
      if (_live(epoch)) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _create() async {
    final request = _review;
    if (_busy || widget.disabled || request == null || _child != null) return;
    if (!widget.controller.rememberFork(request)) {
      setState(() {
        _restorePending();
        _error = '请先核对已有的分叉请求。';
      });
      return;
    }
    final epoch = ++_epoch;
    setState(() {
      _busy = true;
      _submitted = true;
      _error = null;
    });
    try {
      final result = await (widget.controller.commands as ForkRunCommands)
          .createFork(request);
      if (!_live(epoch)) return;
      if (result.runId != request.childRunId ||
          result.workspaceId != widget.run.workspaceId ||
          result.modelId != widget.run.modelId) {
        throw StateError('Unexpected fork receipt');
      }
      setState(() {
        widget.controller.forgetFork(request);
        _child = result.runId;
        _family = null;
        _review = null;
        _instruction.clear();
      });
    } catch (e) {
      if (!_live(epoch)) return;
      setState(() {
        if (e is api.BridgeError &&
            {
              'RUN_FORBIDDEN',
              'CHECKPOINT_ACCESS_REVOKED',
              'RUN_SOURCE_UNAVAILABLE',
              'WORKSPACE_SESSION_ACCESS_REQUIRED',
              'WORKSPACE_REVOKED',
              'STALE_HOST_HANDLE',
            }.contains(e.code)) {
          _family = null;
          _review = null;
          _submitted = false;
          widget.controller.forgetFork(request);
          _source.clear();
          _instruction.clear();
          _error = describeAgentError(e);
        } else if (e is api.BridgeError &&
            {
              'FORK_DEPTH_LIMIT',
              'FORK_LIFETIME_LIMIT',
              'FORK_OCCUPIED_LIMIT',
              'FORK_FAMILY_QUARANTINED',
              'RUN_CONFLICT',
              'CHECKPOINT_HEAD_CHANGED',
              'INVALID_RUN_REQUEST',
            }.contains(e.code)) {
          _family = null;
          _review = null;
          _submitted = false;
          widget.controller.forgetFork(request);
          _error = e.code.startsWith('FORK_')
              ? describeAgentError(e)
              : '创建请求发生冲突，请核对最新检查点和剩余额度。';
        } else {
          _error = describeAgentError(e);
        }
      });
    } finally {
      if (_live(epoch)) {
        setState(() => _busy = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final blocked = _busy || widget.disabled;
    final editable = !blocked && !_submitted;
    final review = _review, child = _child;
    final eligible = {'ready', 'completed'}.contains(widget.run.phase);
    return ExpansionTile(
      title: const Text('创建分叉会话'),
      children: [
        if (child == null) ...[
          if (!eligible && !_submitted) const Text('父会话就绪或完成后可分叉。'),
          TextField(
            key: const ValueKey('fork-source'),
            controller: _source,
            enabled: editable,
            decoration: const InputDecoration(labelText: '来源检查点编号（留空使用当前记录）'),
            onChanged: _edited,
          ),
          TextField(
            key: const ValueKey('fork-instruction'),
            controller: _instruction,
            enabled: editable,
            decoration: const InputDecoration(labelText: '新会话指令'),
            onChanged: _edited,
          ),
          TextField(
            key: const ValueKey('fork-steps'),
            controller: _steps,
            enabled: editable,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(labelText: '划拨步数'),
            onChanged: _edited,
          ),
          TextField(
            key: const ValueKey('fork-calls'),
            controller: _calls,
            enabled: editable,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(labelText: '划拨模型调用次数'),
            onChanged: _edited,
          ),
          if (!_submitted)
            TextButton(
              onPressed: editable && eligible ? _inspect : null,
              child: const Text('核对分叉来源和额度'),
            ),
          if (_family case final f?) ...[
            Text(
              '分叉深度 ${f.depth}/${f.maximumDepth} · 累计子会话 ${f.children}/${f.maximumChildren} · 占用名额 ${f.occupied}/${f.maximumOccupied}',
            ),
            Text('可分配 ${f.remainingSteps} 步、${f.remainingInvocations} 次模型调用'),
          ],
          if (review != null) ...[
            SelectableText(
              '来源 ${review.sourceCheckpointId} · 已核对的最新记录 ${review.reviewedHeadId}',
            ),
            Text(
              '从父会话划拨 ${review.maxSteps} 步、${review.maxInvocations} 次模型调用。子会话的工具操作需要重新批准。',
            ),
            SelectableText('新会话编号 ${review.childRunId}'),
            FilledButton(
              onPressed: blocked ? null : _create,
              child: Text(_submitted ? '核对原分叉请求' : '划拨额度并创建'),
            ),
          ],
        ] else ...[
          SelectableText('已创建分叉会话 $child'),
          TextButton(
            onPressed: blocked
                ? null
                : () => widget.controller.load(
                    child,
                    expectedWorkspace: widget.run.workspaceId,
                  ),
            child: const Text('打开分叉会话'),
          ),
        ],
        if (_busy) const LinearProgressIndicator(),
        if (_error case final message?) Text(message),
      ],
    );
  }
}
