"""Offline tests for stable selection, build receipts and failed updates."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from types import SimpleNamespace
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import engine as e


class EngineTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = Path(temp.name)
        self.pin = json.loads(e.LOCK.read_text())["codex"]
        lock = root/"engines.lock"
        lock.write_bytes(e.LOCK.read_bytes())
        self.enterContext(patch.multiple(e, CACHE=root/"cache", OLD_CACHE=root/"old",
                                         SOURCE=root/"source", PATCHES=root/"patches", LOCK=lock))
        e.CACHE.mkdir()

    def test_latest_is_numeric_and_dereferences_annotated_tags(self):
        lines = [char*40+"\trefs/tags/rust-v"+version for char, version in [
            ("a", "0.9.9"), ("b", "0.10.0^{}"), ("c", "0.10.0"),
            ("d", "0.11.0-alpha.1"), ("e", "0.11.0-rc.1"), ("f", "0.11.0-beta")]]
        self.assertEqual(e.latest_stable("\n".join(lines)), ("0.10.0", "b"*40))
        with self.assertRaises(ValueError):
            e.latest_stable("\n".join(lines[3:]))

    def test_locked_versions_change_only_for_workspace(self):
        local = b'[[package]]\nname="cli"\nversion = "0.0.0"\n'
        external = b'[[package]]\nname="dep"\nversion = "1.0.0"\nsource="registry"\n'
        self.assertEqual(e.release_lock(local+external, "2.1.0"),
                         local.replace(b"0.0.0", b"2.1.0")+external)
        with self.assertRaises(ValueError):
            e.release_lock(external.replace(b"1.0.0", b"0.0.0"), "2.1.0")

    def test_cache_requires_tests_and_rejects_changed_artifacts(self):
        folder = e.CACHE/"fixture"
        folder.mkdir()
        for name in ("codex", "LICENSE", "NOTICE"):
            (folder/name).write_text("test only")
        (folder/"codex").chmod(0o700)
        record = dict(build_id="cache", files={p.name:e.digest(p) for p in folder.iterdir()})
        e.atomic(folder/"build.json", record)
        self.assertEqual(e.compile_engine(None, None, None, None, "cache", folder, None, {}), record)
        with self.assertRaises(ValueError):
            e.stage_engine(folder, "cache")
        record["tested_adapter"] = e.adapter_id()
        e.atomic(folder/"build.json", record)
        stage = e.stage_engine(folder, "cache")
        self.assertEqual((stage/"Helpers/codex").read_text(), "test only")
        self.assertTrue((stage/"Resources/Licenses/Codex/NOTICE").is_file())
        (folder/"codex").write_text("changed")
        with self.assertRaises(ValueError):
            e.stage_engine(folder, "cache")

    def test_release_guard_rejects_private_paths_even_when_the_receipt_matches(self):
        folder=e.CACHE/"path-fixture"
        folder.mkdir()
        for name in ("codex","LICENSE","NOTICE"):
            (folder/name).write_text("build path: "+str(e.CACHE/"target/test"))
        (folder/"codex").chmod(0o700)
        record=dict(build_id="fixture",files={p.name:e.digest(p) for p in folder.iterdir()})
        e.atomic(folder/"build.json",record)
        with self.assertRaisesRegex(ValueError,"private path"):
            e.verified(folder,"fixture")

    def test_migration_moves_cache_once_and_repairs_local_git_paths(self):
        e.CACHE.rmdir()
        (e.OLD_CACHE/"upstream.git").mkdir(parents=True)
        cfg = e.OLD_CACHE/"cargo/git/checkouts/crate/rev/.git/config"
        cfg.parent.mkdir(parents=True)
        cfg.write_text(f"url = file://{e.OLD_CACHE}/cargo/git/db/crate")
        inode = cfg.stat().st_ino
        e.migrate_cache()
        e.migrate_cache()
        moved = e.CACHE/cfg.relative_to(e.OLD_CACHE)
        self.assertEqual(moved.stat().st_ino, inode)
        self.assertEqual(moved.read_text(), f"url = file://{e.CACHE}/cargo/git/db/crate")
        self.assertFalse(e.OLD_CACHE.exists())

    def test_reference_swap_preserves_edits_and_rolls_back_on_lock_failure(self):
        repo = e.CACHE/"upstream.git"
        subprocess.run(["git", "init", "-q", "--bare", repo], check=True)

        def tree(data):
            blob = e.output(*e.git(repo, "hash-object", "-w", "--stdin"), input=data)
            return e.output(*e.git(repo, "mktree"), input=f"100644 blob {blob}\tfile\n")

        old, new = tree("first"), tree("second")
        manifest = {"schema": 1, "codex": {"commit": old}}
        e.atomic(e.LOCK, manifest)
        cached = e.CACHE/"sources"/old
        cached.mkdir(parents=True)
        (cached/"file").write_text("first")
        e.publish_source(repo, manifest["codex"])
        self.assertFalse(cached.exists())
        pending = {"commit": new}
        real_atomic = e.atomic

        def fail_lock(path, value):
            if path == e.LOCK:
                raise OSError("lock unavailable")
            real_atomic(path, value)

        with patch.object(e, "materialize", lambda r, p, d: e.unpack(r, p["commit"], d)):
            with patch.object(e, "atomic", side_effect=fail_lock), self.assertRaises(OSError):
                e.publish_source(repo, pending, manifest)
            self.assertEqual((e.SOURCE/"file").read_text(), "first")
            (e.SOURCE/"file").write_text("my edit")
            with self.assertRaisesRegex(ValueError, "Local changes"):
                e.publish_source(repo, pending, manifest)
            self.assertEqual((e.SOURCE/"file").read_text(), "my edit")
            self.assertEqual(json.loads(e.LOCK.read_bytes()), manifest)
            (e.SOURCE/"file").write_text("first")
            e.publish_source(repo, pending, manifest)
            self.assertEqual((e.SOURCE/"file").read_text(), "second")
            self.assertEqual(json.loads(e.LOCK.read_bytes())["codex"], pending)

    def test_patch_order_and_cache_key(self):
        e.PATCHES.mkdir()
        def change(before, after):
            return f"--- a/test\n+++ b/test\n@@ -1 +1 @@\n-{before}\n+{after}\n"
        (e.PATCHES/"02.patch").write_text(change("two", "three"))
        (e.PATCHES/"01.patch").write_text(change("one", "two"))
        work = e.CACHE/"build"
        (work/"codex-rs").mkdir(parents=True)
        for name in ("LICENSE", "NOTICE", "codex-rs/Cargo.toml", "codex-rs/Cargo.lock",
                     "codex-rs/rust-toolchain.toml"):
            (work/name).touch()
        (work/"test").write_text("one\n")
        patches = e.patch_set()
        e.apply_patches(work, patches)
        self.assertEqual((work/"test").read_text(), "three\n")
        with patch.object(e, "output", return_value="test"):
            def identity(files):
                return e.cache_id(self.pin, {}, work, files)
            self.assertNotEqual(identity(patches), identity({}))
            self.assertNotEqual(identity(patches), identity(dict(patches, **{"02.patch": b"changed"})))

    def test_failed_check_never_moves_the_lock(self):
        old = e.LOCK.read_bytes()
        rev = "f"*40
        next_pin = dict(self.pin, version="99.0.0", commit=rev)
        with patch.object(e, "output", return_value=rev+"\trefs/tags/rust-v99.0.0"), \
             patch.object(e, "repository"), patch.object(e, "source_pin", return_value=next_pin), \
             patch.object(e, "toolchain"), patch.object(e, "cache_id", return_value="trial"), \
             patch.object(e, "compile_engine"), patch.object(e, "check", side_effect=ValueError("failed check")), \
             patch.object(e.platform, "machine", return_value="arm64"), \
             patch.object(e.platform, "system", return_value="Darwin"):
            with self.assertRaisesRegex(ValueError, "failed check"):
                e.execute(SimpleNamespace(action="update", ssh=False, offline=False))
        self.assertEqual(e.LOCK.read_bytes(), old)


if __name__ == "__main__":
    unittest.main()
