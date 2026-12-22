"""Negative tests use private in-memory contract copies only."""
import json
from pathlib import Path
import runpy
import unittest

script = runpy.run_path(str(Path(__file__).with_name("verify-personal-result-contract.py")))


class ResultContract(unittest.TestCase):
    def setUp(self):
        self.doc = json.loads((script["ROOT"]/"contracts/personal-account/text-result.v1.json").read_bytes())
        self.get = self.doc["paths"][script["READ"]]["get"]
        self.schemas = self.doc["components"]["schemas"]
        script["check"](self.doc)

    def denied(self):
        with self.assertRaises(ValueError):
            script["check"](self.doc)

    def test_no_write(self):
        self.doc["paths"][script["READ"]]["post"] = self.get
        self.denied()

    def test_no_order_fallback(self):
        self.get["security"].append({"TextOrderBearer":[]})
        self.denied()

    def test_no_pairing_confusion(self):
        self.schemas["TextResultApproval"]["properties"]["scope"]["const"] = "jobs:read"
        self.denied()

    def test_requires_both_identifiers(self):
        self.get["parameters"].pop()
        self.denied()

    def test_no_signed_download(self):
        self.schemas["PersonalTextResult"]["properties"]["signed_url"] = {"type":"string"}
        self.denied()

    def test_no_duplicate_scope(self):
        with self.assertRaises(ValueError):
            json.loads('{"scope":"text:result","scope":"jobs:read"}',object_pairs_hook=script["unique"])


if __name__ == "__main__":
    unittest.main()
