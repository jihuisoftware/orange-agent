#!/usr/bin/env python3.12
"""Qualify the compute browser from a clean selected Web source, optionally including real local team inference."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
from local_test_model_memory import weight_slot

ROOT=Path(__file__).resolve().parents[1]
def main():
    p=argparse.ArgumentParser()
    p.add_argument("--web-repo",type=Path,required=True)
    p.add_argument("--environment",type=Path,default=ROOT/".local")
    p.add_argument("--npm-cache",type=Path)
    p.add_argument("--live-team",action="store_true")
    a=p.parse_args();web=a.web_repo.resolve(strict=True)
    commit=subprocess.check_output(["git","rev-parse","HEAD"],cwd=web,text=True).strip()
    npm=(a.npm_cache or web/".local/npm-cache").resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="unbuilt-compute-source-") as raw:
        src=Path(raw).resolve()/"web";src.mkdir()
        with tempfile.TemporaryFile() as stream:
            subprocess.run(["git","archive","--format=tar",commit],cwd=web,stdout=stream,check=True);stream.seek(0)
            with tarfile.open(fileobj=stream) as tar:tar.extractall(src,filter="data")
        assert not (src/"apps/web/dist").exists() and not (src/"apps/web/node_modules").exists()
        command=[sys.executable,ROOT/"scripts/check-web-compute.py","--web-repo",src,"--npm-cache",npm]
        env=dict(os.environ)
        if a.live_team:
            env_root=a.environment.resolve(strict=True);runtime=env_root/"model-runtime";model=json.loads((ROOT/"config/local-model.lock.json").read_bytes())["model"]
            assert model["sha256"]=="74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db"
            env.update(ORANGE_TEST_MODEL_RUNTIME_ROOT=str(runtime),ORANGE_TEST_USER_CONFIG_FILE=str(env_root/"identity/user-config.json"),
                       ORANGE_TEST_OIDC_CONFIG_FILE=str(env_root/"identity/admin-config.json"))
            command.extend(["--team-text","--database-url-file",env_root/"database-url"])
            with weight_slot(runtime/(model["sha256"]+".gguf"),model):
                result=subprocess.run(command,cwd=ROOT,env=env,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,timeout=2000)
        else:result=subprocess.run([*command,"--prepare-web-only"],cwd=ROOT,env=env,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,timeout=600)
        print(result.stdout,flush=True);result.check_returncode()
        facts,=[json.loads(l) for l in result.stdout.splitlines() if l.startswith('{"private_web_build"')]
        assert facts["source_files"]>0 and not facts["consumed_preexisting_dist"]
        assert not (src/"apps/web/dist").exists() and not (src/"apps/web/node_modules").exists() and not (src/".local/tls/key.pem").exists()
        if a.live_team:assert "PASS explicit Web checkout with actual owned API/Worker/Counter and Chrome" in result.stdout
        print(json.dumps(dict(server=subprocess.check_output(["git","rev-parse","HEAD"],cwd=ROOT,text=True).strip(),web=commit,
             source_checkout_untouched=True,original_index_required=False,actual_team_compute=a.live_team,private_build=facts)),flush=True)
if __name__=="__main__":main()
