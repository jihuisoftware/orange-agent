"""Offline tests for stable selection, build receipts and failed updates."""
import json
from pathlib import Path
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
        self.enterContext(patch.multiple(e, CACHE=root, LOCK=lock))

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
        self.assertEqual(e.compile_engine(None, None, None, None, "cache", folder, None), record)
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
