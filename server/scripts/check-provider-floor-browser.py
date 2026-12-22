"""Verify actual Chrome, current supplier authority and a committed PUT followed by loss of its reply."""
import argparse
import json
import os
from pathlib import Path
import selectors
import shutil
import subprocess
import sys
import tempfile
from urllib.parse import urlsplit,unquote

from acceptance_origins import reserve_origins
from owned_postgres import database
from platform_package_smoke import listening
from provider_rate_fixture import price,session,uid
from web_compute_checkout import built_compute_web

ROOT=Path(__file__).resolve().parents[1]


def main():
    p=argparse.ArgumentParser()
    p.add_argument("--environment",type=Path,required=True);p.add_argument("--web-repo",type=Path,required=True)
    p.add_argument("--bin-directory",type=Path,required=True);p.add_argument("--npm-cache",type=Path,required=True)
    a=p.parse_args();shared=a.environment.resolve(strict=True);web=a.web_repo.resolve(strict=True)
    assert not subprocess.check_output(["git","status","--porcelain"],cwd=web)
    source=subprocess.check_output(["git","rev-parse","HEAD"],cwd=ROOT,text=True).strip()
    web_commit=subprocess.check_output(["git","rev-parse","HEAD"],cwd=web,text=True).strip()
    config=shared/"identity/user-config.json";spec=json.loads(config.read_bytes());origin=spec["user_origin"]
    assert origin=="https://127.0.0.1:43122" and urlsplit(spec["issuer"]).hostname in ("127.0.0.1","localhost")
    node=Path(shutil.which("node")).resolve(strict=True)
    with built_compute_web(web,node,a.npm_cache) as (checkout,build), database(shared/"database-url","orange_floor_browser_") as (_,url),tempfile.TemporaryDirectory() as private:
        reserve_origins(43122);subprocess.run([sys.executable,checkout/"scripts/local-tls.py"],cwd=checkout,check=True)
        db=urlsplit(url);pg=dict(os.environ,PGHOST=db.hostname,PGPORT=str(db.port or 5432),PGUSER=unquote(db.username or ""),PGPASSWORD=unquote(db.password or ""),PGDATABASE=unquote(db.path[1:]))
        psql=shutil.which("psql") or "/opt/homebrew/opt/postgresql@17/bin/psql"
        def sql(q):
            result=subprocess.run([psql,"-X","-w","-Atq","-v","ON_ERROR_STOP=1"],input=q,text=True,env=pg,capture_output=True,check=True)
            return result.stdout.strip()
        env=dict(PATH=os.defpath,ORANGE_ENV="development",DATABASE_URL=url,ORANGE_ARTIFACT_ROOT=private,ORANGE_USER_CONFIG_FILE=str(config),ORANGE_USER_BIND="127.0.0.1:0",ORANGE_METRICS_BIND="127.0.0.1:0")
        with listening(a.bin_directory.resolve(strict=True)/"orange-user-api",env,"User API") as api:
            assert sql("SELECT max(version) FROM _sqlx_migrations WHERE success")=="105"
            owner,actor,token=session(sql,spec["issuer"]);org=uid();sql(f"INSERT INTO owners(owner_id) VALUES('{org}'); INSERT INTO organizations(organization_id,name) VALUES('{org}','Floor test'); INSERT INTO memberships(organization_id,user_id,role) VALUES('{org}','{actor}','admin')")
            _,_,personal_price,_=price(sql,owner);_,_,team_price,_=price(sql,org)
            app=checkout/"apps/web"
            driver=[node,app/"scripts/real-supplier-floor.mjs"]
            with subprocess.Popen(driver,cwd=app,env={**os.environ,"CI":"true"},stdin=subprocess.PIPE,stdout=subprocess.PIPE,text=True) as child:
                try:
                    child.stdin.write(json.dumps(dict(api=api,site=str(app/"dist"),cookie="__Host-orange-user="+token,owner=owner,org=org,personal_price=personal_price,team_price=team_price))+"\n");child.stdin.flush()
                    selector=selectors.DefaultSelector();selector.register(child.stdout,selectors.EVENT_READ)
                    def result():
                        if not selector.select(100):raise RuntimeError("No supplier browser receipt within deadline")
                        line=child.stdout.readline()
                        if not line:raise RuntimeError("Browser ended before receipt")
                        return json.loads(line)
                    first=result();assert first["personal_revision"]=="1" and first["retry_same_key"] and first["team_revision"]=="1"
                    assert sql("SELECT count(*) FROM provider_rate_revisions")=="2"
                    sql(f"UPDATE memberships SET role='member' WHERE organization_id='{org}' AND user_id='{actor}'")
                    child.stdin.write('{"withdrawn":true}\n');child.stdin.flush()
                    end=result();assert end["team_get"]==403 and end["team_put"]==403 and end["controls_hidden"]
                    child.stdin.close();child.stdin=None;child.wait(timeout=30);assert child.returncode==0
                    assert sql("SELECT count(*) FROM provider_rate_revisions")=="2" and sql("SELECT count(*) FROM ledger_transactions")=="0"
                finally:
                    if child.poll() is None:child.terminate();child.wait(timeout=15)
            print(json.dumps(dict(server=source,web=web_commit,site_sha256=build["index_sha256"],browser=first,withdrawal=end,stored_revisions=2,ledger_postings=0)),flush=True)

if __name__=="__main__":main()
