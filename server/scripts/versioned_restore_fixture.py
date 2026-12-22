"""Inspect signed capabilities only against the test-owned loopback versioned bucket."""
from http.client import HTTPConnection
from urllib.parse import parse_qs, unquote, urlsplit
import json
import time
import uuid

from artifact_object_versions import private_requests


class VersionedRestore:
    def __init__(self, endpoint, bucket, credentials, folder):
        self.origin = urlsplit(endpoint)
        if self.origin.hostname != "127.0.0.1" or self.origin.scheme != "http":
            raise ValueError("Disposable loopback provider required")
        self.bucket = bucket
        self.provider = private_requests(endpoint,bucket,credentials,folder)
        key = folder/"restore-storage-credentials.json"
        key.write_text(json.dumps({"access_key":credentials["accessKey"],"secret_key":credentials["secretKey"]}))
        key.chmod(0o600)
        self.config = folder/"restore-storage.json"
        self.config.write_text(json.dumps({"endpoint":endpoint,"bucket":bucket,"region":"us-east-1","prefix":"restore-fixture","credentials_file":str(key)}))
        self.config.chmod(0o600)
        self.request_key = str(uuid.uuid4())

    def raw_get(self, cap):
        url = urlsplit(cap["url"])
        if (url.scheme,url.netloc) != (self.origin.scheme,self.origin.netloc):
            raise ValueError("Signed capability escaped the fixture origin")
        path = "/"+self.bucket+"/"
        query = parse_qs(url.query)
        if not url.path.startswith(path) or len(query.get("versionId",[])) != 1:
            raise ValueError("Capability did not bind a provider version")
        conn=HTTPConnection(self.origin.hostname,self.origin.port,timeout=8)
        try:
            conn.request("GET",url.path+"?"+url.query)
            response=conn.getresponse()
            return response.status,response.read(65536)
        finally:conn.close()

    def capture(self, grant, deleted, content):
        status,raw=grant(deleted,self.request_key)
        if status!=200:raise RuntimeError("Previous binary did not grant an original download")
        self.cap=json.loads(raw)
        if self.raw_get(self.cap)!=(200,content):raise RuntimeError("Previous capability did not serve the original bytes")
        self.content=content

    def deny(self, grant, deleted):
        for key in (self.request_key,str(uuid.uuid4())):
            status,raw=grant(deleted,key)
            if status not in (403,409,410) or "url" in json.loads(raw):
                raise RuntimeError("Deleted version was granted after revocation")

    def recovered(self, grant, deleted, retained, retained_content, grant_count):
        original_count=grant_count()
        self.deny(grant,deleted)
        cutoff=int(self.cap["expires_at_unix"])
        remaining=cutoff-time.time()
        if remaining>61:raise RuntimeError("Original grant exceeded its bounded lifetime")
        time.sleep(max(0,remaining+2))
        self.deny(grant,deleted)
        if self.raw_get(self.cap)[0]!=403:raise RuntimeError("Original capability accepted after its deadline")
        url=urlsplit(self.cap["url"])
        version=parse_qs(url.query)["versionId"][0]
        key=unquote(url.path.removeprefix("/"+self.bucket+"/"))
        status,_,content=self.provider("GET",key,query={"versionId":version})
        if status!=200 or content!=self.content:raise RuntimeError("Expected the backed-up provider version to still exist independently of platform suppression")
        if original_count!=1 or grant_count()!=original_count:raise RuntimeError("Denied reads changed durable grant records")
        status,raw=grant(retained,str(uuid.uuid4()))
        if status!=200 or self.raw_get(json.loads(raw))!=(200,retained_content):raise RuntimeError("Unrelated preserved version was not readable")
        print("PASS expired original URL and fresh grant denied after real restore while the exact deleted provider version still exists",flush=True)
