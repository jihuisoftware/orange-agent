import 'src/rust/api/goals.dart' as api;

/// The Rust host owns version checks, model dispatch and durable results.
class GoalJournal {
  const GoalJournal(this.handle);
  final String handle;
  Future<List<api.GoalSummary>> list() => api.listTextGoals(handle: handle);
  Future<api.GoalCheckpoint> load(String id) =>
      api.loadTextGoal(handle: handle, id: id);
  Future<api.GoalCheckpoint> selected(String id, String revision) =>
      api.loadTextGoalRevision(handle: handle, id: id, revision: revision);
  Future<api.GoalCheckpoint> create(
    String objective,
    String criterion, {
    api.GoalOrigin? origin,
  }) => origin == null
      ? api.createTextGoal(
          handle: handle,
          objective: objective,
          criterion: criterion,
        )
      : api.createStudioTextGoal(
          handle: handle,
          objective: objective,
          criterion: criterion,
          origin: origin,
        );
  Future<api.GoalCheckpoint> edit(
    api.GoalCheckpoint g,
    String proposal, {
    List<String>? approved,
  }) => api.editTextGoal(
    handle: handle,
    id: g.id,
    revision: g.revision,
    proposal: proposal,
    approvedSteps: approved,
  );
  Future<api.GoalCheckpoint> configure(
    api.GoalCheckpoint g,
    api.GoalRules? rules,
  ) => api.setGoalRules(
    handle: handle,
    id: g.id,
    revision: g.revision,
    rules: rules,
  );
  Future<api.GoalCheckpoint> invoke(
    api.GoalCheckpoint g,
    String request,
    String model,
  ) => api.runTextGoalStep(
    handle: handle,
    id: g.id,
    revision: g.revision,
    requestId: request,
    modelId: model,
    retryUncertain: false,
  );
  Future<api.GoalCheckpoint> accept(api.GoalCheckpoint g) =>
      api.acceptTextGoal(handle: handle, id: g.id, revision: g.revision);
  Future<void> delete(api.GoalSummary g) =>
      api.deleteTextGoal(handle: handle, id: g.id, revision: g.revision);
}
