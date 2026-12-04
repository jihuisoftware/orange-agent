"""Independent release expectation for legacy-to-current SQLite acceptance."""
from contextlib import contextmanager
import json
import shutil
import sqlite3
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def verify_current_journal(db):
    expected = json.loads((ROOT / "config/journal-schema.json").read_bytes())["user_version"]
    actual = db.execute("PRAGMA user_version").fetchone()[0]
    assert type(expected) is int and expected >= 31 and actual == expected, (actual, expected)
    required = {("table", "local_skill_packages"), ("table", "local_skill_selections"),
                ("table", "local_run_skills"), ("trigger", "local_run_skill_owner"),
                ("trigger", "immutable_local_run_skill"), ("view", "available_skill_versions")}
    if expected>=45:
        required.update({("table","agent_pause_receipts"),("view","agent_pause_busy_effects"),("trigger","pause_model_barrier"),("trigger","pause_effect_barrier")})
    if expected>=44:
        required.update({("table","agent_tool_view_changes"),("table","agent_tool_view_snapshots"),("trigger","validate_tool_view_snapshot")})
    if expected>=43:
        required.update({("table","agent_input_host"),("table","agent_run_inputs"),("index","pending_agent_inputs"),("trigger","transition_agent_input"),("trigger","discard_workspace_agent_inputs")})
    if expected>=42:
        required.update({("table","agent_threads"),("table","agent_thread_runs"),("trigger","bind_legacy_run"),("trigger","retain_thread_run")})
    if expected >= 36:
        required.update({("table","saved_knowledge_collections"),("index","saved_knowledge_pending"),
                         ("trigger","retire_workspace_saved_knowledge")})
    if expected >= 37:
        required.update({("table","runtime_checkpoint_format"),("table","runtime_checkpoints"),("table","runtime_checkpoint_heads"),("trigger","advance_checkpoint_head"),("trigger","checkpoint_predecessor"),
                         ("trigger","immutable_runtime_checkpoint"),("trigger","retain_runtime_checkpoint")})
    if expected >= 38:
        required.update({("table","runtime_forks"),("index","runtime_forks_parent"),("trigger","immutable_fork"),("trigger","retain_fork"),("trigger","validate_fork"),("index","runtime_fork_events")})
    if expected >= 39:
        required.update({("table","runtime_fork_positions"),("table","runtime_fork_fences"),("view","runtime_fork_capacity"),("trigger","propagate_fork_revocation")})
    if expected >=40:
        required.update({("table","local_schedule_consents"),("table","local_schedule_heads"),("table","local_schedule_inputs"),("trigger","local_schedule_scrub")})
    if expected>=41:
        required.update({("table","local_schedule_activations"),("table","local_schedule_occurrences"),("trigger","validate_local_occurrence"),("view","local_schedule_in_flight")})
    objects = set(db.execute("SELECT type, name FROM sqlite_schema"))
    assert required <= objects, required - objects
    return actual


@contextmanager
def inspect_closed_journal(database):
    """Read committed pages from a private replica of a fixture after its prior process exited."""
    with tempfile.TemporaryDirectory(prefix="journal-inspection-") as copy_dir:
        replica = Path(copy_dir) / database.name
        shutil.copyfile(database, replica)
        for suffix in ("-wal", "-journal"):
            sidecar = database.with_name(database.name + suffix)
            if sidecar.exists():
                shutil.copyfile(sidecar, replica.with_name(replica.name + suffix))
        db = sqlite3.connect(replica)
        try:
            db.execute("PRAGMA query_only=ON")
            yield db
        finally:
            db.close()
