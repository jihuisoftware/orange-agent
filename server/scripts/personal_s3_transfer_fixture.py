"""Faults confined to one ephemeral loopback SeaweedFS bucket."""
import hashlib
import json
from urllib.parse import urlsplit

from artifact_object_versions import private_requests


class TransferBucket:
    def __init__(self, endpoint, bucket, writer, reader, folder):
        assert urlsplit(endpoint).hostname == "127.0.0.1" and bucket == "registered-data"
        folder = folder.resolve(strict=True)
        self.provider = private_requests(endpoint, bucket, writer, folder)
        status = private_requests(endpoint, bucket, reader, folder)("GET", query={"versioning": ""})[0]
        assert status == 200, f"Read-only versioning check returned {status}"
        self.prefix = "personal-transfer"
        self.writer = self.config(folder, endpoint, bucket, self.prefix, writer, "writer")
        self.reader = self.config(folder, endpoint, bucket, self.prefix, reader, "reader")
        self.other = self.config(folder, endpoint, bucket, "different", writer, "other")
        self.key = None
        self.version = None

    @staticmethod
    def config(folder, endpoint, bucket, prefix, credentials, role):
        key = folder / f"private-{role}.json"
        key.write_text(json.dumps(dict(access_key=credentials["accessKey"], secret_key=credentials["secretKey"])))
        key.chmod(0o600)
        path = folder / f"trial-{role}.json"
        path.write_text(json.dumps(dict(endpoint=endpoint, region="us-east-1", bucket=bucket,
                                        prefix=prefix, credentials_file=str(key))))
        path.chmod(0o600)
        return path

    def supersede(self, key, expected):
        self.key = f"{self.prefix}/{key}"
        status, headers, body = self.provider("GET", self.key)
        assert status == 200 and hashlib.sha256(body).hexdigest() == expected
        self.version = headers["x-amz-version-id"]
        # Same length, different bytes. Reads must use the immutable version.
        changed = bytes([body[0] ^ 1]) + body[1:]
        code, info, _ = self.provider("PUT", self.key, data=changed)
        assert code == 200 and info["x-amz-version-id"] != self.version
        assert self.provider("GET", self.key)[2] == changed
        assert self.provider("GET", self.key, {"versionId": self.version})[2] == body

    def replace_marker(self):
        key = f"{self.prefix}/.orange-artifact-root"
        code, headers, value = self.provider("GET", key)
        assert code == 200 and len(value) == 36
        prior = headers["x-amz-version-id"]
        code, headers, _ = self.provider("PUT", key, data=value)
        assert code == 200
        new = headers["x-amz-version-id"]
        assert new != prior
        return key, prior, new

    def restore_marker(self, change):
        key, prior, new = change
        assert self.provider("DELETE", key, {"versionId": new})[0] in (200, 204)
        assert self.provider("GET", key)[1]["x-amz-version-id"] == prior

    def remove_fixture_pin(self):
        # Last test only. It is never valid to adopt the newer replacement.
        assert self.key and self.version
        assert self.provider("DELETE", self.key, {"versionId": self.version})[0] in (200, 204)
        assert self.provider("GET", self.key, {"versionId": self.version})[0] == 404
        assert self.provider("GET", self.key)[0] == 200
