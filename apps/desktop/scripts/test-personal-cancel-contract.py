import json
from pathlib import Path
import runpy
import unittest

module=runpy.run_path(str(Path(__file__).with_name("verify-personal-cancel-contract.py")))


class CancelContract(unittest.TestCase):
    def setUp(self):
        self.api=json.loads((module["ROOT"]/"contracts/personal-account/text-cancel.v1.json").read_bytes())
        module["check"](self.api)
        self.post=self.api["paths"][module["CANCEL"]]["post"]
        self.schemas=self.api["components"]["schemas"]

    def reject(self):
        with self.assertRaises(ValueError):
            module["check"](self.api)

    def test_read_does_not_write(self):
        self.api["paths"][module["READ"]]["post"]=self.post
        self.reject()

    def test_stale_cannot_be_hidden(self):
        self.post["responses"].pop("412")
        self.reject()

    def test_no_order_grant(self):
        self.post["security"].append({"TextOrderBearer":[]})
        self.reject()

    def test_no_bypass(self):
        self.schemas["CancelPersonalText"]["properties"]["force"]={"type":"boolean"}
        self.reject()

    def test_exact_consent(self):
        self.schemas["CancelPersonalText"]["properties"]["consent"]={"const":True}
        self.reject()

    def test_no_implicit_headers(self):
        for param in self.post["parameters"]:
            with self.subTest(param=param["name"]):
                param["required"]=False
                self.reject()
                param["required"]=True

    def test_no_ambiguous_grant(self):
        with self.assertRaises(ValueError):
            json.loads('{"scope":"text:cancel","scope":"jobs:read"}',object_pairs_hook=module["unique"])


if __name__=="__main__":
    unittest.main()
