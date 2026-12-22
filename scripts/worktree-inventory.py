#!/usr/bin/env python3
"""Show worktree usage or explicitly restore one locally retired checkout."""
import argparse
import fcntl
import json
import os
from pathlib import Path
import re
import subprocess

ROOT = Path(__file__).resolve().parents[1]
LOG = ROOT / "services_plan/execution/maintenance"
INDEX = LOG / "worktree-retirement-20261214.json"
COMPONENTS = ("server", "desktop", "web", "admin")
TOTAL_LIMIT = 10


def git(repo, *args):
    return subprocess.check_output(
        ["git", "--no-optional-locks", "-C", repo, *args], text=True
    ).rstrip("\n")


def inventory():
    records = git(ROOT, "worktree", "list", "--porcelain", "-z").split("\0\0")
    paths = [Path(r.split("\0", 1)[0][9:]) for r in records if r.startswith("worktree ")]
    for path in paths:
        print("active" if path.is_dir() else "missing", path)
    print("monorepo", len(paths), "worktree(s)")


def checkout(key, apply):
    entry = json.loads(INDEX.read_text())["retired"].get(key)
    if not entry or not entry["removed"] or key != entry["path"]:
        raise SystemExit("No completed retirement for that path")
    repo = ROOT / entry["repo"]
    path = ROOT / key
    sha = entry["head"]
    if (repo not in [ROOT / ("orange-agent-" + c) for c in COMPONENTS]
            or path.resolve() != path or not re.fullmatch("[a-f0-9]{40}", sha)):
        raise SystemExit("Unexpected checkout or commit")
    if not (repo / ".git").is_dir():
        print(key, sha, "legacy Git object and local archive")
        if apply:
            raise SystemExit("Restore only in an isolated directory using the archived repository. No existing files were changed.")
        return
    if path.parent == repo / ".local/worktrees":
        stored = repo / ".local/worktree-data" / path.name
    elif path.parent.parent == LOG.parent / ".local" and path.name == repo.name:
        stored = LOG.parent / ".local/worktree-data" / path.parent.name / path.name
    else:
        raise SystemExit("Unexpected checkout location")
    if os.path.lexists(path) or stored.resolve() != stored:
        raise SystemExit("Checkout already exists or stored path is redirected")
    items = [Path(item) for item in entry["items"]]
    if items and entry["data"] != str(stored.relative_to(ROOT)):
        raise SystemExit("Unexpected data directory")
    for item in items:
        if (not item.parts or item.is_absolute() or ".." in item.parts or ".git" in item.parts
                or (stored / item).parent.resolve() != (stored / item).parent
                or not os.path.lexists(stored / item)):
            raise SystemExit(f"Unsafe or missing data path {item}")
    branch = entry["branch"]
    if branch:
        if (not branch.startswith("refs/heads/") or git(repo, "rev-parse", branch) != sha):
            raise SystemExit("Original branch changed. Inspect the recorded commit manually.")
        args = [path, branch[len("refs/heads/"):]]
    else:
        args = ["--detach", path, sha]
    print(key, sha, branch or "detached", f"local entries={len(items)}")
    if not apply:
        return
    git(repo, "worktree", "add", *args)
    moved = []
    try:
        if git(path, "rev-parse", "HEAD") != sha:
            raise RuntimeError("Unexpected checkout revision")
        for item in items:
            target = path / item
            if os.path.lexists(target) or target.parent.resolve() != target.parent:
                raise RuntimeError(f"Conflicting checkout path {item}")
            target.parent.mkdir(parents=True, exist_ok=True)
            (stored / item).rename(target)
            moved.append(item)
    except BaseException:
        for item in reversed(moved):
            if os.path.lexists(stored / item):
                raise RuntimeError(f"Recovery conflict at {item}")
            (path / item).rename(stored / item)
        raise


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--lookup", metavar="ORIGINAL_RELATIVE_PATH")
    parser.add_argument("--restore", action="store_true", help="Recreate only the specified checkout")
    options = parser.parse_args()
    if options.lookup:
        with (LOG / "maintenance.lock").open("r+") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            checkout(options.lookup, options.restore)
    elif options.restore:
        parser.error("--restore requires --lookup")
    else:
        inventory()
