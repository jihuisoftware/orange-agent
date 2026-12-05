"""Exercise owner fencing through the installed development Job HTTP entry point."""
import contextlib
import http.client
import json
import os
import secrets
from urllib.parse import urlsplit

from platform_package_smoke import listening


class JobClient:
    def __init__(self, root, binary, dsn):
        self.binary = binary
        self.dsn = dsn
        self.token = secrets.token_hex(32)
        self.identity = root / "job-identities.json"
        self.identity.touch(mode=0o600)
        self.identity.write_text(json.dumps([{"owner_id":"buyer","token":self.token}]))

    @contextlib.contextmanager
    def as_login(self, role):
        env=dict(PATH=os.defpath,DATABASE_URL=self.dsn(role),ORANGE_ENV="development",ORANGE_BIND="127.0.0.1:0",
                 ORANGE_DEV_IDENTITIES_FILE=str(self.identity),ORANGE_METRICS_BIND="127.0.0.1:0")
        with listening(self.binary,env,"Orange development API") as base:
            url=urlsplit(base)
            assert url.scheme=="http" and url.hostname=="127.0.0.1"
            yield url

    def request(self, url, path, key, body, expected):
        with contextlib.closing(http.client.HTTPConnection(url.hostname,url.port,timeout=8)) as connection:
            connection.request("POST",path,body=json.dumps(body),headers={
                "Authorization":"Bearer "+self.token,"Idempotency-Key":key,"Content-Type":"application/json"})
            response=connection.getresponse()
            data=json.loads(response.read())
            assert response.status==expected,(path,response.status,data.get("code"))
            return data

    def submit(self, url, status):
        return self.request(url,"/api/v1/jobs","authority-submit",dict(root_budget_id="root",invocation_id="inv",
                            purpose="primary",quote_id="quote",request_projection_digest="b"*64),status)

    def cancel(self,url,job,status,key=None):
        return self.request(url,"/api/v1/jobs/"+job+"/cancel",key or ("cancel-"+job),None,status)

    @staticmethod
    def refused(body):
        assert body["code"]=="OWNER_AUTHORITY_UNAVAILABLE" and body["retry_class"]=="query_original",body
