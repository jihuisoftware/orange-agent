from pathlib import Path
import runpy
import json
import unittest

api=runpy.run_path(str(Path(__file__).with_name("verify-personal-stream-contract.py")))
class StreamContract(unittest.TestCase):
    def setUp(self):
        self.doc=json.loads((api["ROOT"]/"contracts/personal-account/text-stream.v1.json").read_bytes())
        api["check"](self.doc)
        self.read=self.doc["paths"][api["READ"]]["get"]
        self.schemas=self.doc["components"]["schemas"]

    def denied(self):
        with self.assertRaises(ValueError):
            api["check"](self.doc)

    def test_no_ambiguous_scope(self):
        with self.assertRaises(ValueError):
            json.loads('{"scope":"text:stream","scope":"text:order"}',object_pairs_hook=api["unique"])

    def test_no_write(self):
        self.doc["paths"][api["READ"]]["post"]=self.read
        self.denied()

    def test_no_fallback(self):
        self.read["security"].append({"TextResultBearer":[]})
        self.denied()

    def test_no_missing_epoch(self):
        self.read["parameters"].pop()
        self.denied()

    def test_no_commit_substitution(self):
        self.read["responses"]=self.doc["paths"][api["COMMIT"]]["get"]["responses"]
        self.denied()

    def test_no_unbounded_prefix(self):
        self.schemas["Preview"]["properties"]["text"]["maxLength"]=1000000
        self.denied()

    def test_no_actions_or_paid_effects(self):
        self.schemas["Observation"]["properties"]["tool_calls"]={}
        self.denied()

    def test_cursor_cannot_be_floating_point(self):
        self.schemas["Observation"]["properties"]["seq"]["type"]="number"
        self.denied()

if __name__=="__main__":
    unittest.main()
