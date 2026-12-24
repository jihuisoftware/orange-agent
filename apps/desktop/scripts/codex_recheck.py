"""Optional synthetic Codex draft -> real Orange-Project patch-set rehearsal.

Only a fixed arithmetic expression in a newly created fixture is eligible for
the test approval. No caller-supplied project directory or commands.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess

from environment import APP, tool_environment

SOURCE = "lib/math.dart"
TEST = "test/math_test.dart"
BROKEN = "int add(int a, int b) => a - b;"


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


def evidence(output, name):
    found = re.findall(rf"^{name} digest: ([a-f0-9]{{64}})$", output, re.MULTILINE)
    require(len(found) == 1, "Expected one verified " + name)
    return found[0]


def exercise(root, runner, get_proposal):
    require(root.parent == Path("/private/tmp") and root.name.startswith("oa-chat-test-")
            and root.stat().st_mode & 0o077 == 0, "Private rehearsal directory required")
    exe = runner.resolve(strict=True)
    env, tools = tool_environment()
    repo = root / "arithmetic"
    home = root / "runner-home"
    home.mkdir(mode=0o700)
    repo.mkdir(mode=0o700)
    (repo / "lib").mkdir()
    (repo / "test").mkdir()
    (repo / "pubspec.yaml").write_text("name: arithmetic\n")
    (repo / "pubspec.lock").write_bytes((APP / "pubspec.lock").read_bytes())
    (repo / SOURCE).write_text(BROKEN)
    (repo / TEST).write_text("""import 'package:flutter_test/flutter_test.dart';
import 'package:arithmetic/math.dart';
void main() {
  test('identity', () { expect(add(4, 0), 4); });
  test('positive', () { expect(add(3, 2), 5); });
  test('negative', () { expect(add(1, -3), -2); });
}
""")
    tool_env = dict(PATH="/usr/bin:/bin", HOME=str(home), PUB_CACHE=env["PUB_CACHE"],
                    ORANGE_DART=str((tools["flutter"].parent / "cache/dart-sdk/bin/dart").resolve()))

    def run(*args, code=0, body=None):
        result = subprocess.run([exe, args[0], repo, *args[1:]], cwd=root, env=tool_env,
                                capture_output=True, text=True, timeout=150,
                                input=json.dumps(body) if body else "")
        require(result.returncode == code,
                f"{args[0]} exited {result.returncode}: {result.stderr[:320]}")
        # The helper prints a recovery token to stderr before changing
        # any file and repeats it in the completed stdout receipt.
        if args[0] == "apply" and code == 0:
            require(evidence(result.stdout, "rollback") == evidence(result.stderr, "rollback"),
                    "Recovery and final approval tokens differ")
        return result.stdout

    def snapshot():
        return {p.relative_to(repo).as_posix(): p.read_bytes() for p in repo.rglob("*") if p.is_file()}

    original = snapshot()
    baseline = run("check-set", TEST, code=1)
    require("passed=1 failed=2" in baseline, "Expected two real failing tests")
    stamp = evidence(baseline, "scope")
    print("CODEX_BASELINE passed=1 failed=2", flush=True)
    get_proposal()
    draft = root / "codex-draft.json"
    require(not draft.is_symlink() and draft.stat().st_size <= 1024, "Unexpected draft")
    patch = json.loads(draft.read_bytes())
    require(set(patch) == {"before", "after"} and patch["before"] == BROKEN and
            re.fullmatch(r"int add\(int a, int b\) => *a *\+ *b *;", patch["after"]),
            "Only the known addition fix may run in this fixture")
    edit = dict(key=hashlib.sha256(SOURCE.encode()).hexdigest(), **patch)
    preview = run("patch-set", TEST, body=dict(snapshot=stamp, edits=[edit]))
    require("recheck passed=3 failed=0" in preview and original == snapshot(), "Invalid preview")
    approval = evidence(preview, "apply")
    run("apply", "0" * 64, code=2)
    require(original == snapshot(), "Unapproved write")
    applied = run("apply", approval)
    require("recheck passed=3 failed=0" in applied, "No successful recheck")
    correct = {**original, SOURCE: patch["after"].encode()}
    require(correct == snapshot(), "Unexpected file change")
    undo = evidence(applied, "rollback")
    run("apply", approval, code=2)
    require(correct == snapshot(), "Replayed approval changed output")
    restored = run("rollback", undo)
    require("recheck passed=1 failed=2" in restored and original == snapshot(), "Rollback mismatch")
    print("CODEX_RECHECK isolated=true passed=3 failed=0 wrong_approval=denied replay=denied restored=true")
