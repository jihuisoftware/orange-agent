import 'package:flutter/material.dart';

import 'agent_controller.dart';
import 'run_phase.dart';
import 'src/rust/api/host.dart' as api;

class CheckpointHistoryPanel extends StatefulWidget {
  const CheckpointHistoryPanel({
    super.key,
    required this.commands,
    required this.runId,
    required this.revision,
    required this.disabled,
  });
  final CheckpointHistoryCommands commands;
  final String runId, revision;
  final bool disabled;
  @override
  State<CheckpointHistoryPanel> createState() => _CheckpointHistoryPanelState();
}

class _CheckpointHistoryPanelState extends State<CheckpointHistoryPanel> {
  final _id = TextEditingController();
  api.CheckpointHistoryPageView? _page;
  api.CheckpointHistoryCursorView? _next;
  api.RunCheckpointView? _receipt;
  String? _message;
  bool _open = false, _busy = false;
  int _epoch = 0;
  @override
  void dispose() {
    _epoch++;
    _id.dispose();
    super.dispose();
  }

  void _clear({required bool dropCursor}) {
    _epoch++;
    _busy = false;
    _receipt = null;
    _page = null;
    _message = null;
    if (dropCursor) {
      _next = null;
      _id.clear();
    }
  }

  @override
  void didUpdateWidget(covariant CheckpointHistoryPanel old) {
    super.didUpdateWidget(old);
    final changed =
        old.runId != widget.runId || old.commands != widget.commands;
    if (changed || old.revision != widget.revision) {
      _clear(dropCursor: changed);
    }
  }

  bool _live(int epoch) => mounted && _open && epoch == _epoch;
  Future<void> _load(api.CheckpointHistoryCursorView? cursor) async {
    if (!_open || _busy || widget.disabled) return;
    final epoch = ++_epoch;
    setState(() {
      _busy = true;
      _page = null;
      _receipt = null;
      _message = null;
    });
    try {
      final page = await widget.commands.checkpointHistory(
        widget.runId,
        3,
        cursor,
      );
      if (!_live(epoch)) return;
      if (page.runId != widget.runId ||
          cursor != null && page.anchorCheckpointId != cursor.anchorId) {
        throw StateError('Unexpected checkpoint page');
      }
      setState(() {
        _page = page;
        _next = page.nextCursor;
      });
    } catch (error) {
      if (_live(epoch)) {
        setState(() {
          _next = null;
          _id.clear();
          _message = describeAgentError(error);
        });
      }
    } finally {
      if (_live(epoch)) setState(() => _busy = false);
    }
  }

  Future<void> _lookup(String id) async {
    if (!_open ||
        _busy ||
        widget.disabled ||
        !RegExp(r'^[A-Za-z0-9_.:-]{1,128}$').hasMatch(id)) {
      return;
    }
    final epoch = ++_epoch;
    setState(() {
      _busy = true;
      _receipt = null;
      _message = null;
    });
    try {
      final found = await widget.commands.readCheckpointReceipt(
        widget.runId,
        id,
      );
      if (!_live(epoch)) return;
      if (found != null &&
          (found.runId != widget.runId || found.checkpointId != id)) {
        throw StateError('Unexpected receipt');
      }
      setState(() {
        _receipt = found;
        if (found == null) _message = '此会话未找到该编号。';
      });
    } catch (error) {
      if (_live(epoch)) {
        setState(() {
          _page = null;
          _next = null;
          _id.clear();
          _message = describeAgentError(error);
        });
      }
    } finally {
      if (_live(epoch)) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final blocked = widget.disabled || _busy,
        rows = _page?.checkpoints,
        receipt = _receipt;
    return ExpansionTile(
      title: const Text('已保存的检查点记录'),
      onExpansionChanged: (open) {
        setState(() {
          _open = open;
          if (!open) _clear(dropCursor: true);
        });
        if (open) _load(null);
      },
      children: [
        if (_busy) const LinearProgressIndicator(),
        if (rows != null && rows.isEmpty) const Text('此会话还没有历史记录。'),
        if (_page?.anchorCheckpointId case final anchor?)
          SelectableText('本次查询上界 $anchor'),
        if (rows != null)
          for (final entry in rows)
            ListTile(
              key: ValueKey('checkpoint-history-${entry.checkpointId}'),
              title: Text('第 ${entry.depth} 个检查点 · ${phaseLabel(entry.phase)}'),
              subtitle: Text(entry.checkpointId),
              onTap: blocked ? null : () => _lookup(entry.checkpointId),
            ),
        Wrap(
          children: [
            TextButton(
              onPressed: blocked ? null : () => _load(null),
              child: const Text('从最新记录查询'),
            ),
            if (_next != null)
              TextButton(
                onPressed: blocked ? null : () => _load(_next),
                child: const Text('读取更早的检查点'),
              ),
          ],
        ),
        TextField(
          controller: _id,
          enabled: !blocked,
          maxLength: 128,
          decoration: const InputDecoration(labelText: '原检查点编号'),
          onChanged: (_) => setState(() {
            _receipt = null;
            _message = null;
          }),
        ),
        TextButton(
          onPressed:
              blocked || !RegExp(r'^[A-Za-z0-9_.:-]{1,128}$').hasMatch(_id.text)
              ? null
              : () => _lookup(_id.text),
          child: const Text('核对指定回执'),
        ),
        if (receipt != null) ...[
          SelectableText('原记录 ${receipt.checkpointId}'),
          if (receipt.parentCheckpointId case final parent?)
            SelectableText('原记录的父编号 $parent'),
          Text(
            '事件水位 ${receipt.eventWatermark} · ${phaseLabel(receipt.phase)} · 批准记录 ${receipt.recordedApprovals} 项',
          ),
        ],
        if (_message case final message?) Text(message),
      ],
    );
  }
}
