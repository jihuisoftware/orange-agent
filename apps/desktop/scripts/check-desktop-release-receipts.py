"""Regression test for independently indexed attestations when desktop releases have identical bytes."""
import json
from pathlib import Path
import tempfile
from desktop_release_receipts import verified_variants,for_source,publish


def rejected(fn):
    try:fn()
    except ValueError:return
    raise AssertionError("Invalid source receipt accepted")


def main():
    with tempfile.TemporaryDirectory() as raw:
        root=Path(raw)
        digest="1"*64
        first=dict(source="a"*40,sha256=digest,archive="orange-desktop-macos-arm64-"+digest[:16]+".tar.gz",clean_builds=2,bytes=3)
        second=dict(first,source="b"*40)
        native=(root/first["archive"]).with_suffix(".json")
        native.write_text(json.dumps(first))
        assert for_source(root,first["source"])==first
        for doc in (first,second,second):publish(root,doc)
        assert for_source(root,first["source"])==first and for_source(root,second["source"])==second
        rejected(lambda:publish(root,dict(second,bytes=4)))
        rejected(lambda:publish(root,dict(second,archive="../outside.tar.gz")))
        rejected(lambda:for_source(root,first["source"],native))
        third_digest="2"*64
        different=dict(second,sha256=third_digest,archive="orange-desktop-macos-arm64-"+third_digest[:16]+".tar.gz")
        publish(root,different)
        rejected(lambda:for_source(root,second["source"]))
        rows=verified_variants(root,second["source"])
        assert [entry for _,entry in rows]==[second,different]
        conflict=root/different["archive"].replace(".tar.gz",".tar.json")
        replacement=root/"conflicting-fixture.json"
        replacement.write_text(json.dumps(dict(different,bytes=4)))
        replacement.replace(conflict)
        rejected(lambda:verified_variants(root,second["source"]))
        conflict.unlink()
        selected=root/"by-source"/second["source"]/native.name
        assert for_source(root,second["source"],selected)==second
    print("PASS same-byte desktop versions, legacy lookup, conflicting receipts, explicit selection and foreign-source refusal")


if __name__=="__main__":main()
