from pathlib import Path
import json
import runpy
import unittest

module=runpy.run_path(str(Path(__file__).with_name("verify-personal-media-contract.py")))


class MediaContract(unittest.TestCase):
    def setUp(self):
        self.doc=json.loads((module["ROOT"]/"contracts/personal-account/media.v1.json").read_bytes())
        module["check"](self.doc)
        self.paths=self.doc["paths"]
        self.upload=self.paths[module["ENTRY"]]["put"]
        self.schemas=self.doc["components"]["schemas"]

    def denied(self):
        with self.assertRaises(ValueError):
            module["check"](self.doc)

    def test_original_version(self):
        self.paths[module["CONTENT"]]["delete"]["parameters"].pop(1)
        self.denied()

    def test_no_paths(self):
        self.schemas["Artifact"]["properties"]["path"]={"type":"string"}
        self.denied()

    def test_no_implicit_approval(self):
        for field in self.upload["parameters"]:
            with self.subTest(name=field["name"]):
                field["required"]=False
                self.denied()
                field["required"]=True

    def test_wrong_grant(self):
        self.upload["security"].append({"TextOrderBearer":[]})
        self.denied()

    def test_no_arbitrary_binary(self):
        self.upload["requestBody"]["content"]["application/octet-stream"]={}
        self.denied()

    def test_no_unbounded_pixels(self):
        self.schemas["Capabilities"]["properties"]["png_pixels"]["const"]=1000000000
        self.denied()

    def test_retention(self):
        self.paths[module["CONTENT"]]["get"]["responses"].pop("410")
        self.denied()

    def test_duplicate_field(self):
        with self.assertRaises(ValueError):
            json.loads('{"scope":"media:manage","scope":"jobs:read"}',object_pairs_hook=module["unique"])


if __name__=="__main__":
    unittest.main()
