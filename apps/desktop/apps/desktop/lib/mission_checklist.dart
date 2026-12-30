import 'dart:async';

import 'package:flutter/material.dart';

import 'memory_fact.dart' show sameMemoryAccess;
import 'memory_purpose.dart';
import 'src/rust/api/memory.dart';
import 'src/rust/api/studio.dart';

/// These functions stay on the desktop. Neither the memory session token nor
/// the checklist belongs to the independently runnable objective.
typedef MissionMemory = ({
  String handle,
  StudioProject project,
  MemorySelection? Function() access,
});

class MissionChecklist extends ChangeNotifier {
  MissionChecklist(this.source, this.live);

  final MissionMemory source;
  final bool Function() live;
  ProjectRecallQuery? _query;
  List<ProjectRecallHit> _rows = const [];
  final _chosen = <String>{};
  Timer? _watch;
  int _epoch = 0;
  bool _refreshing = false;
  bool _disposed = false;
  bool loading = false;
  bool _needsChoice = false;
  String? notice;

  static List<String> requiredRefs(Map item) =>
      (item['local_checks'] as List?)?.cast<String>() ?? const [];

  bool _authorized(ProjectRecallQuery q) =>
      !_disposed && live() && sameMemoryAccess(source.access(), q.selection);

  static bool gated(String op, Object? action) =>
      op == 'delegate_mission' ||
      op == 'confirm_mission_step' ||
      op == 'control_mission' &&
          const {
            'accept',
            'accept_conflicts',
            'resume',
            'apply_replan',
          }.contains(action);

  StudioMissionCheck? selection(Map item) {
    final required = requiredRefs(item);
    if (_chosen.isEmpty && required.isEmpty) return null;
    final q = _query;
    if (q == null ||
        !_authorized(q) ||
        q.question != item['objective'] ||
        required.isNotEmpty &&
            (_chosen.length != required.length ||
                !_chosen.containsAll(required))) {
      throw const FormatException('请重新核对委托时选择的项目记忆。');
    }
    final proofs = [
      for (final h in _rows)
        if (_chosen.contains(h.missionReference)) h.receipt,
    ];
    if (proofs.length != _chosen.length ||
        proofs.isEmpty ||
        proofs.length > 3) {
      throw const FormatException('项目记忆版本已变化。');
    }
    return StudioMissionCheck(query: q, receipts: proofs);
  }

  bool ready(Map item) {
    if (loading || _needsChoice) return false;
    try {
      selection(item);
      return true;
    } on FormatException {
      return false;
    }
  }

  void clear() {
    _epoch++;
    _watch?.cancel();
    _query = null;
    _rows = const [];
    _chosen.clear();
    notice = null;
    loading = false;
    _refreshing = false;
  }

  void _expired() {
    final selected = _chosen.isNotEmpty;
    _needsChoice = _needsChoice || selected;
    clear();
    notice = selected ? '已选记忆发生变化，请重新核对后再继续。' : '当前记忆不可用，请核对项目授权。';
    notifyListeners();
  }

  Future<List<ProjectRecallHit>> _read(ProjectRecallQuery q) async {
    final hits = await recallProjectMemoriesV2(handle: source.handle, query: q);
    return hits
        .where(
          (h) =>
              h.missionReference != null &&
              !h.clipped &&
              h.alternatives == 0 &&
              h.target.projectId == q.projectId &&
              h.target.projectRevision == q.projectRevision,
        )
        .toList(growable: false);
  }

  Future<void> _verify(int epoch, ProjectRecallQuery q) async {
    if (epoch != _epoch || _refreshing || _disposed) return;
    if (!_authorized(q)) return _expired();
    _refreshing = true;
    try {
      final hits = await _read(q);
      if (epoch != _epoch || _disposed) return;
      if (!_authorized(q) ||
          !_rows.every(
            (r) => hits.any(
              (h) =>
                  h.receipt == r.receipt &&
                  h.missionReference == r.missionReference &&
                  h.excerpt.text == r.excerpt.text,
            ),
          )) {
        _expired();
      }
    } catch (_) {
      if (epoch == _epoch && !_disposed) _expired();
    } finally {
      if (epoch == _epoch) _refreshing = false;
    }
  }

  Future<void> load(Map item) async {
    if (!live() || loading || _disposed) return;
    _needsChoice = _needsChoice || _chosen.isNotEmpty;
    clear();
    final access = source.access();
    if (access == null) return _expired();
    final n = _epoch;
    final q = ProjectRecallQuery(
      projectId: source.project.id,
      projectRevision: source.project.revision,
      selection: access,
      question: item['objective'] as String,
    );
    loading = true;
    notifyListeners();
    try {
      final rows = await _read(q);
      if (n != _epoch || _disposed) return;
      if (!_authorized(q)) return _expired();
      final required = requiredRefs(item);
      if (required.isNotEmpty) {
        if (!rows
            .map((r) => r.missionReference)
            .toSet()
            .containsAll(required)) {
          return _expired();
        }
        _chosen.addAll(required);
        _needsChoice = false;
      }
      _rows = required.isEmpty
          ? rows
          : rows.where((r) => required.contains(r.missionReference)).toList();
      _query = q;
      if (_rows.isEmpty) {
        notice = '没有匹配且无冲突的完整项目声明。';
      } else {
        _watch = Timer.periodic(
          const Duration(seconds: 2),
          (_) => unawaited(_verify(n, q)),
        );
      }
    } catch (_) {
      if (n == _epoch && !_disposed) _expired();
    } finally {
      if (n == _epoch && !_disposed) {
        loading = false;
        notifyListeners();
      }
    }
  }

  Widget panel(Map item, bool disabled) {
    final draft = item['state'] == 'draft', required = requiredRefs(item);
    if (!draft && required.isEmpty) return const SizedBox.shrink();
    final q = _query;
    final visible =
        q != null && _authorized(q) && item['objective'] == q.question;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TextButton.icon(
          key: const ValueKey('mission-check-memory'),
          onPressed: loading || disabled ? null : () => load(item),
          icon: const Icon(Icons.fact_check_outlined),
          label: Text(
            draft ? '用项目记忆核对结果（可选，最多 3 条）' : '重新核对 ${required.length} 条项目记忆',
          ),
        ),
        if (required.isNotEmpty || visible)
          const Text('仅在这台电脑核对。后台与设备不会收到记忆原文，已授权的独立任务可继续。重开后须重新授权并核对原版本。'),
        if (_needsChoice && draft)
          TextButton(
            onPressed: disabled
                ? null
                : () {
                    clear();
                    _needsChoice = false;
                    notifyListeners();
                  },
            child: const Text('本次不使用项目记忆'),
          ),
        if (loading) const LinearProgressIndicator(),
        if (notice != null) Text(notice!),
        if (visible)
          for (final row in _rows)
            CheckboxListTile(
              key: ValueKey('mission-reference-${row.missionReference}'),
              contentPadding: EdgeInsets.zero,
              value: _chosen.contains(row.missionReference),
              title: Text(memoryLabel(row.purpose)),
              subtitle: Text(row.excerpt.text),
              onChanged:
                  !draft ||
                      disabled ||
                      _chosen.length >= 3 &&
                          !_chosen.contains(row.missionReference)
                  ? null
                  : (value) {
                      if (!_authorized(q)) return _expired();
                      _needsChoice = false;
                      if (value == true) {
                        _chosen.add(row.missionReference!);
                      } else {
                        _chosen.remove(row.missionReference);
                      }
                      notifyListeners();
                    },
            ),
      ],
    );
  }

  @override
  void dispose() {
    _disposed = true;
    clear();
    super.dispose();
  }
}
