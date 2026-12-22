#!/usr/bin/env python3.12
"""Verify cloud Host credential handling at both real process boundaries; no model is loaded."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import signal
import socket
import ssl
import subprocess
import tempfile
import time
import uuid
from urllib.parse import unquote, urlsplit

from owned_postgres import database
from platform_test_pki import prepare

ROOT=Path(__file__).resolve().parents[1]


def main():
    cli=argparse.ArgumentParser()
    cli.add_argument("--database-url-file",type=Path,default=ROOT/".local/database-url")
    cli.add_argument("--bin-directory",type=Path,help="Existing native development binaries")
    args=cli.parse_args()
    programs=args.bin_directory
    if programs is None:
        rustup=shutil.which("rustup") or "/opt/homebrew/opt/rustup/bin/rustup"
        cargo=Path(subprocess.check_output([rustup,"which","--toolchain","1.97.1","cargo"],text=True).strip())
        env=dict(os.environ,PATH=str(cargo.parent)+os.pathsep+os.environ["PATH"])
        subprocess.run([cargo,"build","--offline","--locked","-p","orange-control-plane","--bin","orange-cloud-host-node","--bin","orange-cloud-host-gateway"],cwd=ROOT,env=env,check=True)
        programs=Path(json.loads(subprocess.check_output([cargo,"metadata","--no-deps","--format-version","1"],cwd=ROOT,env=env))["target_directory"])/"debug"
    programs=programs.resolve(strict=True)
    with tempfile.TemporaryDirectory() as tmp:
        root=Path(tmp);tls=root/"pki";tls.mkdir(mode=0o700);prepare(tls)
        # The CA is public and operators may rotate its target using a link.
        (tls/"platform-host-ca.pem").symlink_to(tls/"host-ca.pem")
        key=tls/"gateway.key"
        env={"PATH":os.defpath,"ORANGE_ENV":"development","ORANGE_CLOUD_HOST_TLS_DIR":str(tls)}
        gateway=programs/"orange-cloud-host-gateway"
        node=programs/"orange-cloud-host-node"
        token="synthetic-"+uuid.uuid4().hex
        config=root/(token+".json")
        env["ORANGE_CLOUD_HOST_CONFIG"]=str(config)
        def denied(program,code):
            proc=subprocess.run([program],cwd=root,env=env,capture_output=True,timeout=6)
            assert proc.returncode==1 and not proc.stdout and token.encode() not in proc.stderr
            row=json.loads(proc.stderr)
            assert row["event"]=="startup_failed" and row["code"]==code and row["class"]=="configuration",row
        config.write_text(json.dumps({token:token}))
        denied(node,"HOST_CONFIGURATION_INVALID")
        config.write_bytes(b" "*131073)
        denied(node,"HOST_CONFIGURATION_INVALID")
        key.chmod(0o644)
        denied(gateway,"HOST_TLS_FILES_INVALID")
        key.chmod(0o600)
        link=root/"extra-link";os.link(key,link)
        denied(gateway,"HOST_TLS_FILES_INVALID");link.unlink()
        target=tls/"original-key";key.rename(target);key.symlink_to(target)
        denied(gateway,"HOST_TLS_FILES_INVALID");key.unlink()
        os.mkfifo(key,0o600)
        denied(gateway,"HOST_TLS_FILES_INVALID");key.unlink()
        key.write_bytes(b"x"*65537);key.chmod(0o600)
        denied(gateway,"HOST_TLS_FILES_INVALID");key.unlink();target.rename(key)
        # Validate the key, certificate and CA even when DATABASE_URL is absent.
        # A configuration refusal here proves that migrations cannot precede TLS validation.
        for name in ("gateway.key","gateway.pem","host-ca.pem"):
            file=tls/name
            original=file.read_bytes()
            file.write_text(token)
            denied(gateway,"HOST_TLS_FILES_INVALID")
            file.write_bytes(original)
        original=key.read_bytes()
        key.write_bytes((tls/"host.key").read_bytes())
        denied(gateway,"HOST_TLS_FILES_INVALID")
        key.write_bytes(original)
        with socket.socket() as available:
            available.bind(("127.0.0.1",0));port=available.getsockname()[1]
        with database(args.database_url_file.resolve(strict=True),"orange_host_keys_") as (_,url):
            env.update(DATABASE_URL=url,ORANGE_CLOUD_HOST_BIND=f"127.0.0.1:{port}")
            db=urlsplit(url)
            pg=dict(os.environ,PGHOST=db.hostname,PGPORT=str(db.port or 5432),PGUSER=unquote(db.username),
                    PGPASSWORD=unquote(db.password or ""),PGDATABASE=db.path[1:],PGCONNECT_TIMEOUT="5")
            psql=shutil.which("psql") or "/opt/homebrew/opt/postgresql@17/bin/psql"
            def migrated():
                return subprocess.check_output([psql,"-X","-w","-Atq","-v","ON_ERROR_STOP=1","-c",
                    "SELECT to_regclass('public._sqlx_migrations') IS NOT NULL"],env=pg,text=True,timeout=10).strip()
            assert migrated()=="f"
            key.write_bytes((tls/"host.key").read_bytes())
            denied(gateway,"HOST_TLS_FILES_INVALID")
            assert migrated()=="f", "Invalid Host TLS reached database migration"
            key.write_bytes(original)
            proc=subprocess.Popen([gateway],cwd=root,env=env,stdout=subprocess.PIPE,stderr=subprocess.PIPE)
            try:
                client=ssl.create_default_context(cafile=str(tls/"host-ca.pem"));client.set_alpn_protocols(["h2"])
                client.load_cert_chain(tls/"host.pem",tls/"host.key")
                deadline=time.monotonic()+50
                while True:
                    if proc.poll() is not None:raise RuntimeError("Disposable gateway failed before TLS observation")
                    try:raw=socket.create_connection(("127.0.0.1",port),timeout=2)
                    except OSError:
                        if time.monotonic()>deadline:raise
                        time.sleep(.15)
                        continue
                    with raw,client.wrap_socket(raw,server_hostname="localhost") as channel:
                        assert channel.selected_alpn_protocol()=="h2"
                        assert hashlib.sha256(channel.getpeercert(binary_form=True)).digest()==hashlib.sha256((tls/"gateway.der").read_bytes()).digest()
                    break
                assert migrated()=="t", "Authorized gateway did not migrate its isolated database"
                node_key=tls/"host.key";node_key.chmod(0o644)
                config.write_text(json.dumps({"endpoint":f"https://127.0.0.1:{port}","host_instance_id":"local-fixture",
                        "attestation_digest":"a"*64,"ca":str(tls/"host-ca.pem"),"certificate":str(tls/"host.pem"),"private_key":str(node_key),
                        "journal_dir":str(root/"journal"),"driver_root":str(root),"archive":str(root/"absent"),"python":"/usr/bin/python3"}))
                denied(node,"HOST_TLS_FILES_INVALID")
                assert not (root/"journal").exists()
            finally:
                if proc.poll() is None:proc.send_signal(signal.SIGINT)
                try:stdout,stderr=proc.communicate(timeout=10)
                except subprocess.TimeoutExpired:
                    proc.kill();proc.communicate(timeout=5);raise
            assert proc.returncode==0 and token.encode() not in stdout+stderr
    print("PASS bounded cloud Host key files, redacted configuration errors, no migrations on invalid TLS, actual local gateway TLS handshake and no model execution")


if __name__=="__main__":
    if not __debug__:raise SystemExit("Active assertions required")
    main()
