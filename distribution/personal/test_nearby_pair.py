"""Pairing boundary tests. Never contact the real user service or open a port."""
from pathlib import Path
import importlib.util
import io
import json
import tempfile
import time
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("pair", Path(__file__).with_name("nearby-pair.py"))
pair = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pair)
INFO = ("192.168.1.9", 43138, "a"*64, pair.GENERAL)


class Exchange:
    def __init__(self):
        self.response = None

    def settimeout(self, seconds):
        pass

    def makefile(self, mode):
        return io.BytesIO(b"ORANGE-PAIR/1 0123456789abcdef\n")

    def sendall(self, data):
        self.response = data


class NearbyTest(unittest.TestCase):
    def test_denied_cannot_issue(self):
        ch = Exchange()
        with patch.object(pair, "approve", return_value=False), patch.object(pair, "control") as ctrl:
            pair.handle(ch, "192.168.1.1", INFO, "ABCDEF112233", time.monotonic()+10)
            self.assertEqual(ch.response, b"DENIED\n")
            ctrl.assert_not_called()

    def test_once(self):
        ch = Exchange()
        expires = int(time.time()) + 600
        with tempfile.TemporaryDirectory() as folder:
            offer = Path(folder)/"pair.json"
            def control(action):
                self.assertEqual(action, "pair")
                offer.touch(0o600)
                offer.write_text(json.dumps(dict(device=INFO[2], endpoint="https://192.168.1.9:43138",
                    backend="nvidia-llama.cpp", expires=expires, code="fixture")))
                return dict(file=offer.name, expires=expires)
            with patch.object(pair, "OFFER", offer), patch.object(pair, "control", side_effect=control) as ctrl, \
                 patch.object(pair, "available", return_value=INFO), patch.object(pair, "approve", return_value=True) as allow:
                pair.handle(ch, "192.168.1.1", INFO, "ABCDEF112233", time.monotonic()+10)
                allow.assert_called_once()
                ctrl.assert_called_once_with("pair")
                self.assertFalse(offer.exists())
                self.assertEqual(json.loads(ch.response)["code"],"fixture")

    def test_no_replacement_of_other_pending_pair(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder)/"pair.json"
            path.write_text("existing")
            with patch.object(pair, "OFFER", path), patch.object(pair, "control") as ctrl:
                with self.assertRaises(ValueError):
                    pair.issue(INFO)
                ctrl.assert_not_called()
                self.assertEqual(path.read_text(), "existing")


if __name__ == "__main__":
    unittest.main()
