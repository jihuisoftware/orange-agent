#!/usr/bin/env python3
"""Reclaim cold personal build caches in the monorepo. Never traverse legacy archives."""
import argparse
from contextlib import ExitStack
import fcntl
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import time

ROOT = Path(__file__).resolve().parents[1]
LOG = ROOT / "services_plan/execution/maintenance"
COMPONENTS = (ROOT / "server", ROOT / "apps/desktop")
DAY = 86400
TAG = b"Signature: 8a477f597d28d172789f06886806bc55"


def git(repo, *args):
    return subprocess.check_output(["git", "-C", repo, *args])


def live_paths():
    files = subprocess.check_output(["/usr/sbin/lsof", "-nP", "-a", "-u", str(os.getuid()), "-F", "n"])
    names = []
    own = False
    for line in files.splitlines():
        if line.startswith(b"p"):
            own = line[1:] == str(os.getpid()).encode()
        elif not own and line.startswith(os.fsencode("n" + str(ROOT) + "/")):
            names.append(os.fsdecode(line[1:]))
    commands = subprocess.check_output(["ps", "-axo", "command="]).decode(errors="replace")
    return names, commands


def in_use(path, live):
    names, commands = live
    return (str(path) in commands or any(n == str(path) or n.startswith(str(path) + "/") for n in names)
            or (path.parent.name == "worktrees" and ("worktrees/" + path.name) in commands))


def plain(path):
    return path.is_dir() and path.resolve() == path and path.is_relative_to(ROOT)


def old(path, cutoff):
    return path.lstat().st_mtime < cutoff


def cold_tree(path, cutoff):
    # Files can be rewritten without changing their parent's modification time.
    if not old(path, cutoff):
        return False
    def fail(error):
        raise error
    return all(old(Path(directory) / name, cutoff)
               for directory, dirs, files in os.walk(path, onerror=fail)
               for name in dirs + files)


def ancillary(tree):
    scripts = tree / "scripts"
    if plain(scripts):
        for directory, dirs, _ in os.walk(scripts):
            if "__pycache__" in dirs:
                dirs.remove("__pycache__")
                cache = Path(directory) / "__pycache__"
                if plain(cache) and all(p.is_file() and not p.is_symlink() and p.suffix == ".pyc"
                                        for p in cache.iterdir()):
                    yield cache
            dirs[:] = [d for d in dirs if not d.startswith(".")]
    for app in ("web", "admin"):
        cache = tree / "apps" / app / "node_modules/.vite"
        if plain(cache):
            yield cache


def generated_cache(tree, cache):
    if not plain(cache):
        return False
    relative = str(cache.relative_to(tree))
    if git(tree, "ls-files", "-z", "--", relative):
        return False
    return subprocess.run(["git", "-C", tree, "check-ignore", "-q", "--", relative]).returncode == 0


def flutter_intermediates(tree):
    app = tree / "apps/desktop"
    if not (app / "pubspec.lock").is_file():
        return
    for relative in (".dart_tool/flutter_build", ".dart_tool/hooks_runner",
                     "build/test_cache", "build/unit_test_assets",
                     "build/macos/Build/Intermediates.noindex", "build/macos/ModuleCache.noindex"):
        cache = app / relative
        if generated_cache(tree, cache):
            yield cache


def cargo_targets(tree):
    yield tree / "target"
    local = tree / ".local"
    if plain(local):
        for pattern in ("*/CACHEDIR.TAG", "acceptance-targets/*/CACHEDIR.TAG", "builds/*/CACHEDIR.TAG"):
            for tag in local.glob(pattern):
                yield tag.parent


def archive_server_outputs(repo, cutoff, live, apply):
    """Retain old generated test results without changing active output paths."""
    local = repo / ".local"
    evidence = local / "evidence"
    if not plain(local) or not plain(evidence):
        return
    for src in sorted(local.iterdir()):
        match = re.fullmatch(r"(web-compute|market-metrics)-[a-z0-9_]{8}", src.name)
        if not match or not plain(src) or in_use(src, live) or not cold_tree(src, cutoff):
            continue
        dest = evidence / match[1] / src.name
        if (not plain(dest.parent) or os.path.lexists(dest)
                or any(not p.is_file() or p.is_symlink() for p in src.iterdir())
                or not generated_cache(repo, src)):
            continue
        if apply:
            if in_use(src, live_paths()) or os.path.lexists(dest) or not cold_tree(src, cutoff):
                continue
            src.rename(dest)
        yield {"from": str(src.relative_to(ROOT)), "to": str(dest.relative_to(ROOT))}


def retention_days(free_bytes):
    if free_bytes < 12 * 1024**3:
        return 1
    return 3 if free_bytes < 40 * 1024**3 else 7


def clean_cargo(tree, target, cutoff, apply, live):
    tag = target / "CACHEDIR.TAG"
    debug = target / "debug"
    if not plain(target) or not plain(debug) or in_use(target, live):
        return 0
    if tag.is_symlink() or not tag.is_file() or not tag.read_bytes().startswith(TAG):
        return 0
    parts = [debug / name for name in (".fingerprint", "incremental", "deps", "build")
             if (debug / name).exists()]
    if not parts or not all(plain(part) and old(part, cutoff) for part in parts):
        return 0
    if not generated_cache(tree, target):
        return 0
    with ExitStack() as locks:
        for name in (".cargo-lock", ".cargo-build-lock", ".cargo-artifact-lock"):
            lock = debug / name
            if name != ".cargo-lock" and not lock.exists():
                continue
            if lock.is_symlink() or not lock.is_file():
                return 0
            stream = locks.enter_context(lock.open("rb"))
            try:
                fcntl.flock(stream, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                return 0
        if not all(cold_tree(part, cutoff) for part in parts):
            return 0
        if apply and in_use(target, live_paths()):
            return 0
        kib = sum(int(subprocess.check_output(["du", "-sk", part]).split()[0]) for part in parts)
        if apply:
            for part in parts:
                shutil.rmtree(part)
        return kib


def maintain(apply, retire):
    live = live_paths()
    now = time.time()
    before = shutil.disk_usage(ROOT).free
    result = {"time": int(now), "apply": apply, "free_before": before, "caches": [], "worktrees": []}
    report = LOG / (str(time.time_ns()) + ".json")
    def checkpoint():
        if apply:
            tmp = report.with_suffix(".tmp")
            tmp.write_text(json.dumps(result, ensure_ascii=False, indent=2) + "\n")
            os.replace(tmp, report)
    result["archived_outputs"] = []
    for move in archive_server_outputs(ROOT / "server", now - 7 * DAY, live, apply):
        result["archived_outputs"].append(move)
        checkpoint()
    for tree in COMPONENTS:
        if not plain(tree) or not (tree / "Cargo.toml").is_file():
            continue
        busy = in_use(tree, live)
        days = retention_days(before)
        cutoff = now - days * DAY
        for target in cargo_targets(tree):
            kib = clean_cargo(tree, target, cutoff, apply, live)
            if kib:
                result["caches"].append({"tree": str(tree.relative_to(ROOT)),
                    "target": str(target.relative_to(tree)), "kib": kib})
                checkpoint()
        if tree.name == "desktop" and days < 7:
            app = tree / "apps/desktop"
            if in_use(app, live):
                continue
            for cache in flutter_intermediates(tree):
                if not cold_tree(cache, cutoff) or (apply and in_use(app, live_paths())):
                    continue
                kib = int(subprocess.check_output(["du", "-sk", cache]).split()[0])
                if apply:
                    shutil.rmtree(cache)
                result["caches"].append({"tree": str(tree.relative_to(ROOT)),
                    "target": str(cache.relative_to(tree)), "kib": kib})
                checkpoint()
        if busy:
            continue
        cutoff = now - 7 * DAY
        for cache in ancillary(tree):
            if not cold_tree(cache,cutoff) or git(tree,"ls-files","--",str(cache)):
                continue
            if apply and in_use(tree,live_paths()):
                continue
            kib = int(subprocess.check_output(["du","-sk",cache]).split()[0])
            if apply:
                shutil.rmtree(cache)
            result["caches"].append({"tree":str(tree.relative_to(ROOT)), "target":str(cache.relative_to(tree)), "kib":kib})
            checkpoint()
    # Only archive cold, unreferenced execution logs. Do not schedule product tests or releases.
    execution = LOG.parent
    rotate = execution / "layout.py"
    python = Path.home() / ".local/bin/python3.12"
    if (apply and python.is_file() and rotate.is_file() and not rotate.is_symlink()
            and (execution / "archive/layout.json").is_file()):
        run = subprocess.run([str(python), "-B", str(rotate), "rotate"], cwd=execution,
                             text=True, capture_output=True)
        result["log_rotation"] = {"exit_code": run.returncode, "result": run.stdout[-300:],
                                  "diagnostic": run.stderr[-500:]}
    result["free_after"]=shutil.disk_usage(ROOT).free
    checkpoint()
    print(json.dumps(result,ensure_ascii=False))


if __name__=="__main__":
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--apply",action="store_true")
    parser.add_argument("--retire-worktrees",action="store_true")
    args=parser.parse_args()
    if args.retire_worktrees:
        parser.error("Legacy checkouts were archived. Worktree retirement is disabled in this workspace.")
    LOG.mkdir(parents=True,exist_ok=True)
    with (LOG/"maintenance.lock").open("a") as guard:
        fcntl.flock(guard,fcntl.LOCK_EX)
        maintain(args.apply,args.retire_worktrees)
