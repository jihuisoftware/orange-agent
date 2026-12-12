#!/usr/bin/env python3.12
"""Verify unsupported earnings against an actual pre-registry User API with installed old and new SDKs."""
import argparse
import http.client
from http.server import BaseHTTPRequestHandler,ThreadingHTTPServer
import json
import os
from pathlib import Path
import subprocess
import threading
from urllib.parse import urlsplit

from account_sdk_acceptance import Clients,INCOME_TOKEN
from owned_postgres import database
from platform_package_smoke import listening
from verified_platform_archive import unpack_archive


def main():
    p=argparse.ArgumentParser()
    p.add_argument("--drivers",type=Path,required=True)
    p.add_argument("--environment",type=Path,required=True)
    p.add_argument("--previous-platform",type=Path,required=True)
    p.add_argument("--sha256",required=True)
    a=p.parse_args();config=a.environment.resolve(strict=True)
    commands=json.loads(a.drivers.read_bytes())
    assert commands["prior_version"]=="0.2.0" and set(commands["current"])==set(commands["previous"])=={"typescript","python","rust"}
    observed=[]
    with unpack_archive(a.previous_platform.resolve(strict=True),a.sha256) as release,database(config/"database-url","orange_sdk_downgrade_") as (_,url):
        binary=release/"bin/orange-user-api"
        assert (release/"migrations/0111_observed_market_authority.sql").is_file() and not (release/"migrations/0112_provider_income_read_keys.sql").exists()
        env=dict(PATH=os.defpath,ORANGE_ENV="development",DATABASE_URL=url,ORANGE_USER_CONFIG_FILE=str(config/"identity/user-config.json"),
                 ORANGE_USER_BIND="127.0.0.1:0",ORANGE_METRICS_BIND="127.0.0.1:0")
        subprocess.run([binary,"--migrate-development"],env=env,check=True,stdout=subprocess.DEVNULL)
        with listening(binary,env,"User API") as backend:
            target=urlsplit(backend)
            class Forward(BaseHTTPRequestHandler):
                def log_message(self,*args):pass
                def do_GET(self):
                    assert self.headers.get_all("Authorization")==["Bearer "+INCOME_TOKEN] and self.headers.get("Cookie") is None
                    conn=http.client.HTTPConnection(target.hostname,target.port,timeout=10)
                    try:
                        conn.request("GET",self.path,headers={"Authorization":self.headers["Authorization"],"Orange-Account-Version":self.headers["Orange-Account-Version"]})
                        res=conn.getresponse();body=res.read(65537);observed.append((self.path,res.status))
                        self.send_response(res.status)
                        if res.getheader("Content-Type"):self.send_header("Content-Type",res.getheader("Content-Type"))
                        self.send_header("Content-Length",str(len(body)));self.end_headers();self.wfile.write(body)
                    finally:conn.close()
            with ThreadingHTTPServer(("127.0.0.1",0),Forward) as proxy:
                thread=threading.Thread(target=proxy.serve_forever,daemon=True);thread.start()
                try:
                    request=dict(origin="http://127.0.0.1:"+str(proxy.server_port),token=INCOME_TOKEN,op="earnings",limit=1)
                    for strict in (False,True):
                        actual=Clients(commands["current"]).call(dict(request,strict=strict))
                        assert actual=={"error":"api","code":"NOT_FOUND","status":404},(actual,observed)
                    assert len(observed)==6 and set(observed)=={("/api/v1/automation/account/earnings?limit=1",404)}
                    assert Clients(commands["previous"]).call(dict(request,op="wallet"))=={"error":"input"}
                    assert len(observed)==6
                finally:proxy.shutdown();thread.join(timeout=5)
    print(json.dumps(dict(archived_schema=111,archive_sha256=a.sha256,languages=sorted(commands["current"]),
                          verified_absent_status=404,verified_api_error="NOT_FOUND",sent_earnings_requests=6,fallback_requests=0,previous_client_network_requests=0)),flush=True)


if __name__=="__main__":main()
