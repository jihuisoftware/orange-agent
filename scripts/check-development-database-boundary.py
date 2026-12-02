#!/usr/bin/env python3.12
"""Exercise development isolation against reserved names and an entirely disposable Unix-socket PostgreSQL cluster."""
import argparse
from contextlib import contextmanager
import http.client
import json
import os
from pathlib import Path
import secrets
import shutil
import signal
import socket
import subprocess
import tempfile
import time
from urllib.parse import urlencode

from platform_test_pki import prepare

ROOT=Path(__file__).resolve().parents[1]
BINS=("orange-api","orange-user-api","orange-admin-api","orange-worker-gateway","orange-cloud-host-gateway")


def binaries():
    rustup=shutil.which("rustup") or "/opt/homebrew/opt/rustup/bin/rustup"
    cargo=Path(subprocess.check_output([rustup,"which","--toolchain","1.97.1","cargo"],text=True).strip())
    env=dict(os.environ,PATH=str(cargo.parent)+os.pathsep+os.environ["PATH"])
    subprocess.run([cargo,"build","--offline","--locked","-p","orange-control-plane","--bins"],cwd=ROOT,env=env,check=True)
    data=subprocess.check_output([cargo,"metadata","--locked","--no-deps","--format-version","1"],cwd=ROOT,env=env)
    return Path(json.loads(data)["target_directory"])/"debug"


@contextmanager
def cluster(root):
    # Only the owning Unix user can traverse the socket directory. TCP is disabled.
    pg=Path("/opt/homebrew/opt/postgresql@17/bin")
    if not (pg/"pg_ctl").is_file():
        pg=Path(shutil.which("pg_ctl") or "/absent/pg_ctl").parent
    data=root/"data";sock=root/"socket";sock.mkdir(mode=0o700)
    subprocess.run([pg/"initdb","-D",data,"-U","orange_fixture","--auth-local=trust","--auth-host=reject","--no-locale","-E","UTF8"],
                   stdout=subprocess.DEVNULL,check=True,timeout=55)
    ctl=[pg/"pg_ctl","-D",data]
    subprocess.run([*ctl,"-l",root/"pg.log","-o",f"-h '' -k {sock} -p 5432","-w","start"],check=True,timeout=45)
    try:
        def sql(statement,db="postgres"):
            return subprocess.check_output([pg/"psql","-X","-w","-h",sock,"-p","5432","-U","orange_fixture","-d",db,
                                           "-Atq","-v","ON_ERROR_STOP=1","-c",statement],text=True,timeout=10).strip()
        yield sock,sql
    finally:
        subprocess.run([*ctl,"-m","fast","-w","stop"],check=True,timeout=45)


def main():
    parser=argparse.ArgumentParser()
    parser.add_argument("--bin-directory",type=Path)
    args=parser.parse_args()
    programs=(args.bin_directory or binaries()).resolve(strict=True)
    marker="synthetic-"+secrets.token_hex(18)
    def expected(program,env,source,argv=()):
        result=subprocess.run([programs/program,*argv],env=env,capture_output=True,timeout=8)
        if result.returncode!=1 or result.stdout or marker.encode() in result.stderr:
            raise ValueError("Missing redacted refusal for "+program)
        if json.loads(result.stderr)!={"event":"startup_failed","code":"CONFIG_DATABASE_ENVIRONMENT_FORBIDDEN",
                                      "class":"configuration","field":"database","source":source,"retryable":False}:
            raise ValueError("Wrong startup error for "+program)
    tmp=Path("/private/tmp") if Path("/private/tmp").is_dir() else Path("/tmp")
    with tempfile.TemporaryDirectory(prefix="oa-db-",dir=tmp) as name:
        root=Path(name);tls=root/"pki";tls.mkdir(mode=0o700);prepare(tls)
        (tls/"platform-host-ca.pem").symlink_to(tls/"host-ca.pem")
        worker=tls/"worker.json";worker.write_text(json.dumps({"gateway_instance_id":"local-namespace-check",
              "server_certificate_file":str(tls/"gateway.pem"),"server_key_file":str(tls/"gateway.key"),"client_ca_file":str(tls/"host-ca.pem")}))
        worker.chmod(0o600)
        ids=root/"identities.json";ids.write_text(json.dumps([{"owner_id":"fixture-owner","token":marker}]))
        env={"PATH":os.defpath,"ORANGE_ENV":"development","ORANGE_CLOUD_HOST_TLS_DIR":str(tls),"ORANGE_WORKER_GATEWAY_CONFIG":str(worker),
             "ORANGE_DEV_IDENTITIES_FILE":str(ids),"ORANGE_USER_CONFIG_FILE":str(root/"user.json"),"ORANGE_ADMIN_CONFIG_FILE":str(root/"admin.json")}
        templates=json.loads((ROOT/"config/environment-names.json").read_bytes())
        regions=json.loads((ROOT/"config/service-regions.json").read_bytes())["regions"]
        preflight=0
        with socket.socket() as unused:
            unused.bind(("127.0.0.1",0));unused.listen();port=unused.getsockname()[1];unused.setblocking(False)
            def url(account,dbname):
                return f"postgresql://{account}:{marker}@127.0.0.1:{port}/{dbname}"
            for stage in ("staging","production"):
                for region in regions:
                    db=templates[stage]["database"].replace("{region}",region)
                    role=templates[stage]["database_role"].replace("{region}",region)
                    for dsn in (url("dev",db),url(role,"dev"),url("dev","dev")+"?dbname="+db,url("dev","dev")+"?user="+role):
                        expected("orange-admin-api",dict(env,DATABASE_URL=dsn),"environment",["--describe-config"])
                        preflight+=1
            for program in BINS:
                expected(program,dict(env,DATABASE_URL=url("dev","orange_prod_us")),
                         "environment" if program in BINS[:3] else "configuration")
            expected("orange-worker-gateway",dict(env,DATABASE_URL=url("dev","orange_staging_hk")),"configuration",["issue-one",str(root/"unused")])
            try:
                pending,_=unused.accept()
            except BlockingIOError:pass
            else:
                pending.close()
                raise ValueError("A reserved destination received a network connection")
        with cluster(root) as (sock,sql):
            sql("CREATE ROLE orange_prod_us_service NOLOGIN")
            sql("CREATE DATABASE orange_fixture_dev");sql("CREATE DATABASE orange_prod_us")
            def dsn(db,**extra):
                return "postgresql://orange_fixture@localhost/"+db+"?"+urlencode({"host":str(sock),**extra})
            migration="SELECT to_regclass('public._sqlx_migrations') IS NOT NULL"
            expected("orange-api",dict(env,DATABASE_URL=dsn("orange_prod_us")),"environment")
            expected("orange-api",dict(env,DATABASE_URL=dsn("orange_fixture_dev",options="-c role=orange_prod_us_service")),"server")
            assert sql(migration,"orange_prod_us")=="f" and sql(migration,"orange_fixture_dev")=="f"
            with socket.socket() as unused:
                unused.bind(("127.0.0.1",0));port=unused.getsockname()[1]
            good=dict(env,DATABASE_URL=dsn("orange_fixture_dev"),ORANGE_BIND=f"127.0.0.1:{port}")
            process=subprocess.Popen([programs/"orange-api"],env=good,stdout=subprocess.PIPE,stderr=subprocess.PIPE)
            try:
                deadline=time.monotonic()+45
                while time.monotonic()<deadline:
                    if process.poll() is not None:raise ValueError("Development API did not start")
                    client=http.client.HTTPConnection("127.0.0.1",port,timeout=2)
                    try:
                        client.request("GET","/healthz");response=client.getresponse();response.read()
                        if response.status==200:break
                    except OSError:pass
                    finally:client.close()
                    time.sleep(.15)
                else:raise ValueError("Development API readiness timed out")
                assert sql(migration,"orange_fixture_dev")=="t" and sql(migration,"orange_prod_us")=="f"
            finally:
                if process.poll() is None:process.send_signal(signal.SIGINT)
                try:out,err=process.communicate(timeout=10)
                except subprocess.TimeoutExpired:
                    process.kill();process.communicate(timeout=5);raise
            assert marker.encode() not in out+err
    print(json.dumps({"regions":len(regions),"reserved_configuration_cases":preflight,"startup_entry_points":len(BINS)+1,
                      "connections_to_reserved_listener":0,"effective_reserved_role_refused":True,"reserved_database_migrated":False,
                      "ordinary_development_health":200,"actual_production_access":False}))


if __name__=="__main__":
    if not __debug__:raise SystemExit("Active assertions required")
    main()
