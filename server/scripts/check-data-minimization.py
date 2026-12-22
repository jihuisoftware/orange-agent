"""Exercise LocalOnly browser editing, explicit upload consent and operational data minimization on the local CPU marketplace."""
import argparse
import hashlib
import tarfile
import tempfile
from contextlib import ExitStack
import os
from pathlib import Path
import re
import subprocess
import sys
from owned_postgres import database
from verified_platform_archive import binaries,unpack_archive

ROOT=Path(__file__).resolve().parents[1]


def main():
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--environment",type=Path,default=ROOT/".local")
    cli.add_argument("--web-repo",type=Path,required=True)
    cli.add_argument("--archive",type=Path)
    cli.add_argument("--sha256")
    cli.add_argument("--static-archive",type=Path)
    cli.add_argument("--static-sha256")
    cli.add_argument("--observe-text-latency",action="store_true")
    args=cli.parse_args()
    if bool(args.static_archive)!=bool(args.static_sha256) or (args.static_sha256 and not re.fullmatch("[0-9a-f]{64}",args.static_sha256)):
        cli.error("Provide the static archive and its full digest together")
    if bool(args.archive)!=bool(args.sha256) or (args.sha256 and not re.fullmatch("[0-9a-f]{64}",args.sha256)):
        cli.error("Provide an archive and its full verified digest together")
    private=args.environment.resolve(strict=True)
    web=args.web_repo.resolve(strict=True)
    node=Path.home()/".nvm/versions/node/v22.23.2/bin/node"
    subprocess.run([node,"--test",web/"apps/web/scripts/compute-privacy-witness.test.mjs"],check=True)
    with ExitStack() as stack:
        installed=stack.enter_context(unpack_archive(args.archive.resolve(strict=True),args.sha256))/"bin" if args.archive else stack.enter_context(binaries(None))
        _,url=stack.enter_context(database(private/"database-url","orange_privacy_capture_"))
        env={k:v for k,v in os.environ.items() if not k.startswith("ORANGE_")}
        env.update(ORANGE_TEST_DATABASE_URL=url,ORANGE_TEST_USER_CONFIG_FILE=str(private/"identity/user-config.json"),
                   ORANGE_TEST_OIDC_CONFIG_FILE=str(private/"identity/admin-config.json"),ORANGE_WEB_COMPUTE_QA_PORT="43128",
                   ORANGE_TEST_MODEL_RUNTIME_ROOT=str(private/"model-runtime"),CARGO_NET_OFFLINE="true")
        if args.static_archive:
            scratch=Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="orange-privacy-site-")))
            with args.static_archive.open("rb") as stream:
                if hashlib.file_digest(stream,"sha256").hexdigest()!=args.static_sha256:
                    raise ValueError("Unexpected static release digest")
                stream.seek(0)
                with tarfile.open(fileobj=stream,mode="r:gz") as bundle:
                    if any(not (m.isreg() or m.isdir()) for m in bundle):raise ValueError("Unexpected static release member")
                    bundle.extractall(scratch,filter="data")
            site=(scratch/"orange-web/site").resolve(strict=True)
            if not (site/"index.html").is_file():raise ValueError("Missing installed user Web index")
            env["ORANGE_WEB_COMPUTE_STATIC_SITE"]=str(site)
        subprocess.run([sys.executable,"scripts/check-web-compute.py","--privacy-capture","--installed-platform-bin",installed,
                        "--web-repo",args.web_repo.resolve(strict=True),*(["--observe-text-latency"] if args.observe_text_latency else [])],cwd=ROOT,env=env,check=True,timeout=1200)
    print("PASS locally scoped browser, server logs, metrics and durable-event minimization",flush=True)


if __name__=="__main__":main()
