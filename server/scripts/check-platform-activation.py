#!/usr/bin/env python3.12
"""Verify control-plane activation against a previously released package and disposable PostgreSQL."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import secrets
import shutil
import subprocess
import sys
import tempfile
from urllib.parse import unquote,urlsplit
import uuid

from owned_postgres import database
from platform_package_smoke import listening
from verified_platform_archive import unpack_archive

ROOT=Path(__file__).resolve().parents[1]


def main():
    cli=argparse.ArgumentParser()
    for prefix in ("candidate","prior"):
        cli.add_argument("--"+prefix,type=Path,required=prefix=="prior")
        cli.add_argument("--"+prefix+"-sha256",required=prefix=="prior")
    cli.add_argument("--environment",type=Path,default=ROOT/".local")
    args=cli.parse_args()
    if bool(args.candidate)!=bool(args.candidate_sha256):cli.error("Supply both candidate archive and SHA-256")
    if args.candidate is None:
        source=subprocess.check_output(["git","rev-parse","HEAD"],cwd=ROOT,text=True).strip()
        dist=ROOT/".local/platform-distributions"
        receipts=(json.loads(f.read_bytes()) for f in dist.glob("*.tar.json"))
        receipt,=(r for r in receipts if r["source"]==source and r["identical_archives"]==2)
        args.candidate=dist/receipt["archive"];args.candidate_sha256=receipt["sha256"]
    assert args.candidate_sha256!=args.prior_sha256
    with (unpack_archive(args.prior,args.prior_sha256) as prior,unpack_archive(args.candidate,args.candidate_sha256) as candidate,
          tempfile.TemporaryDirectory() as tmp,database(args.environment.resolve()/"database-url","orange_activate_") as (_,url)):
        root=Path(tmp).resolve(strict=True);prefix=root/"install";prefix.mkdir(mode=0o700)
        releases=prefix/"releases";releases.mkdir(mode=0o700)
        original=releases/args.prior_sha256
        shutil.copytree(prior,original);original.chmod(0o700)
        current=prefix/"current";current.symlink_to("releases/"+args.prior_sha256)
        key=root/"persistent.key";key.write_bytes(secrets.token_bytes(32));key.chmod(0o600)
        saved=hashlib.sha256(key.read_bytes()).digest()
        cred=root/"database-url";cred.write_text(url);cred.chmod(0o600)
        admin_env={"PATH":os.defpath,"ORANGE_ENV":"development","DATABASE_URL":url,"ORANGE_ADMIN_BIND":"127.0.0.1:0",
                   "ORANGE_ADMIN_CONFIG_FILE":str(args.environment.resolve()/"identity/admin-config.json")}
        with listening(original/"bin/orange-admin-api",admin_env,"Admin API"):
            pass
        db=urlsplit(url);env=dict(os.environ,PGHOST=db.hostname,PGPORT=str(db.port or 5432),PGUSER=unquote(db.username),
                PGPASSWORD=unquote(db.password or ""),PGDATABASE=db.path[1:],PGCONNECT_TIMEOUT="5")
        psql=shutil.which("psql") or "/opt/homebrew/opt/postgresql@17/bin/psql"
        def sql(statement):
            return subprocess.check_output([psql,"-X","-w","-Atq","-v","ON_ERROR_STOP=1"],input=statement,text=True,env=env,timeout=12).strip()
        owner=str(uuid.uuid4())
        sql(f"BEGIN; INSERT INTO owners(owner_id) VALUES('{owner}'); INSERT INTO wallets(owner_id,gift) VALUES('{owner}',17); COMMIT;")
        def versions():
            return dict(line.split("|") for line in sql("SELECT version,encode(checksum,'hex') FROM _sqlx_migrations ORDER BY version").splitlines())
        baseline=versions()
        expected={str(int(f.name.split("_",1)[0])) for f in (candidate/"migrations").glob("*.sql")}
        assert set(baseline)<expected, "Historical release with pending forward migrations required"
        low,checksum=sql("SELECT version,encode(checksum,'hex') FROM _sqlx_migrations ORDER BY version LIMIT 1").split("|")
        tool=candidate/"install-platform.py"
        def source(tree):
            m=json.loads((tree/"manifest.json").read_bytes())
            return m.get("packaging_source",m["source"])
        def attempt(archive=args.candidate,digest=args.candidate_sha256,revision=None,previous=None):
            cmd=[sys.executable,"-I",tool,"--archive",archive,"--sha256",digest,"--source",revision or source(candidate),
                 "--directory",prefix,"--database-url-file",cred]
            if previous:cmd+=["--previous",previous]
            return subprocess.run(cmd,capture_output=True,text=True,timeout=60)
        def denied(proc):
            assert proc.returncode!=0 and not proc.stdout and url not in proc.stderr
        denied(attempt(previous="1"*64))
        denied(attempt(digest="2"*64,previous=args.prior_sha256))
        assert current.resolve()==original and not (releases/args.candidate_sha256).exists()
        sql(f"UPDATE _sqlx_migrations SET checksum=decode('00','hex') WHERE version={int(low)}")
        try:
            denied(attempt(previous=args.prior_sha256))
            assert current.resolve()==original and (original/"bin/orange-user-api").is_file() and versions().keys()==baseline.keys()
        finally:
            sql(f"UPDATE _sqlx_migrations SET checksum=decode('{checksum}','hex') WHERE version={int(low)}")
        with ThreadPoolExecutor(max_workers=2) as pool:
            results=list(pool.map(lambda _:attempt(previous=args.prior_sha256),range(2)))
        for proc in results:proc.check_returncode()
        assert sorted(json.loads(proc.stdout)["changed"] for proc in results)==[False,True]
        assert current.resolve()==releases/args.candidate_sha256
        role=current/"platform-role.py"
        unit=subprocess.check_output([sys.executable,"-I",role,"systemd",current/"config/development-roles.example.json","user-api"],text=True)
        assert str(role) in unit and str(current.resolve()) not in unit,"Restart command lost the active release pointer"
        replay=attempt();replay.check_returncode()
        assert json.loads(replay.stdout)["changed"] is False
        denied(attempt(args.prior,args.prior_sha256,source(prior),args.prior_sha256))
        marker=current/"README.md"
        old=marker.read_bytes();marker.write_bytes(old+b"changed")
        try:denied(attempt())
        finally:marker.write_bytes(old)
        assert current.resolve()==releases/args.candidate_sha256 and original.is_dir()
        final=versions()
        assert final.keys()==expected and all(final[k]==v for k,v in baseline.items())
        assert sql(f"SELECT gift FROM wallets WHERE owner_id='{owner}'")=="17"
        assert hashlib.sha256(key.read_bytes()).digest()==saved and cred.read_text()==url
        print(json.dumps({"prior_source":source(prior),"candidate_source":source(candidate),"migration_conflict_retained_prior":True,
              "previous_schema":max(map(int,baseline)),"activated_schema":max(map(int,final)),"concurrent_switches":1,"repeat_switches":0,"stale_previous_refused":True,"modified_cache_refused":True,
              "retained_development_microcredits":17,"key_preserved":True,"database_recreated":False}),flush=True)


if __name__=="__main__":
    if not __debug__:raise SystemExit("Active assertions required")
    main()
