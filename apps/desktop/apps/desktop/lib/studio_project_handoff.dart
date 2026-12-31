part of 'studio_panel.dart';

/// Hand off only the active editor's persisted request and its live scope.
/// The project assistant still requires its own pairing and execution consent.
extension StudioProjectHandoff on StudioPanelState {
  ProjectInputRef? savedProjectInput(ProjectDraft request) {
    final room = c.room;
    if (!mounted ||
        room == null ||
        c.busy ||
        c.hidden ||
        dirty ||
        c.handle != request.handle ||
        c.projectId != request.project ||
        c.project?.revision != request.revision ||
        linkedFolder != request.workspace ||
        projectInputFor(request.project, room, draft.text) !=
            (text: request.text, origin: request.origin)) {
      return null;
    }
    return (
      project: request.project,
      revision: request.revision,
      session: (id: room.head.id, revision: room.head.revision),
      question: request.origin != null,
    );
  }

  Future<void> enterDesk(
    WorkspaceView folder, {
    String? assistantAttempt,
  }) async {
    if (c.busy || c.hidden || !scopes.contains(folder)) return;
    final text = draft.text;
    if (text.isNotEmpty &&
        validProjectInput(text) &&
        widget.onProjectDraft != null &&
        c.room?.head.unconfirmed != true &&
        c.room?.head.archived != true) {
      final original = c.projectId;
      if (!await _saveEditor() ||
          !mounted ||
          c.hidden ||
          c.busy ||
          original != c.projectId ||
          draft.text != text ||
          dirty ||
          folder != linkedFolder ||
          PersonalNavigation.current(context) != PersonalSection.studio) {
        return;
      }
      final project = c.project;
      if (project == null || project.locked) return;
      widget.onProjectDraft!((
        handle: c.handle,
        project: project.id,
        revision: project.revision,
        workspace: folder,
        origin: null,
        text: text,
        checkpoint: null,
        assistantAttempt: assistantAttempt,
        repairReview: null,
        tests: const [],
      ));
      return;
    }
    widget.onProjectDesk?.call(folder);
  }
}
