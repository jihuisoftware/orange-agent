"""Build-time trust inputs, independent of the user's choices or preferences."""
import base64
import hashlib
import json
from pathlib import Path
import re

ROOT=Path(__file__).resolve().parents[1]


def unique(items):
    obj=dict(items)
    if len(obj)!=len(items):
        raise ValueError("Repeated policy key")
    return obj


def policy():
    config=json.loads((ROOT/"config/personal-update.json").read_bytes(),object_pairs_hook=unique)
    raw=(ROOT/"config/desktop-rehearsal.lock.json").read_bytes()
    if hashlib.sha256(raw).hexdigest()!="b83afd380fcc06ea5f0617e89b237f7fd1325bbc57daacfd4f692196ae743748":
        raise ValueError("Local update archive pins changed")
    if (set(config)!={"format","platform","protocol","feed","local"} or config["format"]!=1
            or config["platform"]!="macos-arm64" or config["protocol"]!=1):
        raise ValueError("Unsupported update policy")
    feed=config["feed"]
    if feed is not None:
        if (set(feed)!={"origin","team","publicKey"} or not re.fullmatch(r"https://[a-z0-9-]+(?:\.[a-z0-9-]+)+",feed["origin"])
                or not re.fullmatch("[A-Z0-9]{10}",feed["team"])
                or len(base64.b64decode(feed["publicKey"],validate=True))!=32):
            raise ValueError("Invalid publisher configuration")
    pins=json.loads(raw)["releases"]
    # Xcode's embedding phase may invoke the system Python 3.9.
    if not isinstance(config["local"],list) or len(config["local"])!=len(pins):
        raise ValueError("Local release inventory differs")
    for item,release in zip(config["local"],pins):
        if item["label"]!=release["label"] or not re.fullmatch("[0-9a-f]{40}",item["cdhash"]):
            raise ValueError("Invalid historical code identity")
        check=release["verification"]
        item.update(archive=release["archive_sha256"],size=release["bytes"],version=check["version"],
                    minimumOS=check["app_minimum_macos"],modelOS=check["model_backend_minimum_macos"],
                    worker=check["worker_pin"]["revision"],runtime=check["runtime_commit"])
    return config
