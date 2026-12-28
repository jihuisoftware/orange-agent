import 'package:flutter/widgets.dart';

import 'src/rust/api/goals.dart' show GoalOrigin, GoalSummary;
import 'src/rust/api/collaboration.dart' show MissionSummary;

typedef GoalLink = ({String id, String revision});
typedef GoalTarget = ({GoalLink link, bool mission});
typedef StudioGoalInput = ({
  String text,
  GoalOrigin origin,
  List<String> outline,
});

/// One foreground host only. No journal writes, model results or approvals.
/// The goal panel is disposed on navigation, so text edits live here instead.
class TextGoalSession with WidgetsBindingObserver {
  TextGoalSession(this.handle) {
    WidgetsBinding.instance.addObserver(this);
  }
  final String handle;
  bool _closed = false, _hidden = false;
  GoalTarget? _next;
  StudioGoalInput? Function()? _studioInput;
  (String, String)? _newDraft;
  final _edits = <String, ({String revision, String text})>{};

  bool matches(String owner) => !_closed && !_hidden && handle == owner;
  bool select(String owner, GoalSummary row) => _select(owner, (
    link: (id: row.id, revision: row.revision),
    mission: false,
  ));
  bool selectMission(String owner, MissionSummary row) => _select(owner, (
    link: (id: row.id, revision: row.revision),
    mission: true,
  ));

  bool _select(String owner, GoalTarget target) {
    if (!matches(owner)) return false;
    _studioInput = null;
    _next = target;
    // Expire an unconsumed navigation request if the target was not mounted.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_next == target) _next = null;
    });
    return true;
  }

  /// Keep the editor as the only source until the target mounts. A failed
  /// navigation must not inject content into the next project's goal editor.
  bool offerStudioInput(String owner, StudioGoalInput? Function() read) {
    if (!matches(owner) ||
        _next != null ||
        _newDraft != null ||
        _studioInput != null) {
      return false;
    }
    _studioInput = read;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (identical(read, _studioInput)) _studioInput = null;
    });
    return true;
  }

  StudioGoalInput? takeStudioInput(String owner) {
    if (!matches(owner)) return null;
    final read = _studioInput;
    _studioInput = null;
    if (_newDraft != null || _next != null) return null;
    return read?.call();
  }

  GoalTarget? take(String owner) {
    if (!matches(owner)) return null;
    final target = _next;
    _next = null;
    return target;
  }

  (String, String)? get draft => matches(handle) ? _newDraft : null;
  void remember(String task, String criterion) {
    if (!matches(handle)) return;
    _newDraft = task.isEmpty && criterion.isEmpty ? null : (task, criterion);
  }

  void edit(GoalLink link, String text, String saved) {
    if (!matches(handle)) return;
    if (text == saved) {
      forget(link.id);
      return;
    }
    _edits[link.id] = (revision: link.revision, text: text);
  }

  bool hasEdit(GoalSummary item) =>
      matches(handle) && _edits[item.id]?.revision == item.revision;

  String? edited(GoalLink link) {
    if (!matches(handle)) return null;
    final edit = _edits[link.id];
    if (edit?.revision != link.revision) {
      forget(link.id);
      return null;
    }
    return edit?.text;
  }

  void forget(String id) {
    _edits.remove(id);
    if (_next?.mission == false && _next?.link.id == id) _next = null;
  }

  void reconcile(String owner, List<GoalSummary> current) {
    if (!matches(owner)) return;
    final revisions = {for (final row in current) row.id: row.revision};
    _edits.removeWhere((id, e) => revisions[id] != e.revision);
  }

  void _clear() {
    _studioInput = null;
    _next = null;
    _newDraft = null;
    _edits.clear();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _hidden = state != AppLifecycleState.resumed;
    if (_hidden) _clear();
  }

  void dispose() {
    _closed = true;
    _clear();
    WidgetsBinding.instance.removeObserver(this);
  }
}
