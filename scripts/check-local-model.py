#!/usr/bin/env python3
"""Actual pinned CPU inference through the private supervised process, no paid calls."""
from local_test_model_memory import check_budget, weight_slot
import argparse
import fcntl
import hashlib
import json
import os
import platform
import stat
from pathlib import Path
import selectors
import shutil
import subprocess
import sys
import tempfile
ROOT=Path(__file__).resolve().parents[1]
PRIVATE=ROOT/'.local/model-runtime'
def sha256(path):
    digest=hashlib.sha256()
    with path.open('rb') as file:
        for block in iter(lambda:file.read(1024*1024),b''):digest.update(block)
    return digest.hexdigest()
def write_private(path,value):
    descriptor=os.open(path,os.O_WRONLY|os.O_CREAT|os.O_NOFOLLOW,0o600)
    with os.fdopen(descriptor,'w') as file:
        metadata=os.fstat(file.fileno())
        if not stat.S_ISREG(metadata.st_mode) or metadata.st_nlink!=1 or metadata.st_mode&0o077:raise RuntimeError('Private regular configuration file required')
        file.truncate(0);json.dump(value,file);file.flush();os.fsync(file.fileno())
def main(assets,live,check_cache,capture=None,both_protocols=False):
    if platform.system() not in ['Darwin','Linux']:raise SystemExit('Unix supervised inference validation only; other targets need independent backend evidence')
    manifest=json.loads((ROOT/'config/local-model.lock.json').read_text())
    report=json.loads((assets/'build.json').read_text())
    binary=assets/'build/bin/llama-server';model=assets/(manifest['model']['sha256']+'.gguf')
    if not model.is_file():raise SystemExit('Pinned official GGUF is missing; no backend launched and no substitute inference used')
    if report['backend_commit']!=manifest['backend']['commit'] or report['gpu_enabled'] is not False:raise SystemExit('Pinned CPU-only build required')
    if sha256(binary)!=report['executable_sha256'] or model.stat().st_size!=manifest['model']['bytes'] or sha256(model)!=manifest['model']['sha256']:raise SystemExit('Artifact verification failed')
    check_budget(manifest['model'])
    rustup=shutil.which('rustup') or '/opt/homebrew/opt/rustup/bin/rustup'
    cargo=Path(subprocess.check_output([rustup,'which','--toolchain','1.97.1','cargo'],text=True).strip())
    environment=os.environ.copy();environment['PATH']=str(cargo.parent)+os.pathsep+environment.get('PATH','')
    subprocess.run([str(cargo),'build','-p','orange-model-runtime','--bin','model-smoke','--bin','orange-model-host','--locked'],cwd=ROOT,env=environment,check=True)
    target=Path(environment.get('CARGO_TARGET_DIR',ROOT/'target')).resolve()/'debug'
    live.mkdir(mode=0o700,exist_ok=True)
    profile=live/'profile.json';client_config=live/'client.json'
    write_private(profile,{'protocol':1,'runtime_directory':str(live),'executable':str(binary),'executable_sha256':report['executable_sha256'],'model':str(model),'model_sha256':manifest['model']['sha256'],'model_bytes':manifest['model']['bytes'],'model_version':'qwen-local-test-v1','context_tokens':2048,'startup_timeout_seconds':120})
    prefix,proxy=capture if capture is not None else ([],{})
    with weight_slot(model,manifest['model']),open(live/'host.log','w',opener=lambda p,f:os.open(p,f,0o600)) as log:
        host=subprocess.Popen([*prefix,str(target/'orange-model-host'),str(profile)],cwd=ROOT,env={'PATH':'/usr/bin:/bin',**proxy},stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=log,text=True)
        try:
            selector=selectors.DefaultSelector();selector.register(host.stdout,selectors.EVENT_READ)
            for _ in range(30):
                if host.poll() is not None:raise RuntimeError('Owned supervisor exited before ready')
                host.stdin.write('ping\n');host.stdin.flush()
                if selector.select(5):break
            else:raise RuntimeError('Supervisor ready deadline exceeded')
            line=host.stdout.readline();ready=json.loads(line)
            if ready['protocol']!=1 or ready['record']['phase']!='ready' or ready['record']['model_sha256']!=manifest['model']['sha256']:raise RuntimeError('Invalid supervised ready record')
            selector.close()
            control_key=(live/'api.key').read_text()
            if not control_key.strip():raise RuntimeError("Missing private socket control key")
            write_private(client_config,{'socket_path':str(live/'engine.sock'),'api_key':control_key})
            environment['ORANGE_LOCAL_MODEL_CONFIG']=str(client_config)
            commands=[[str(target/'model-smoke'),*(["--both-protocols"] if both_protocols else [])]]
            if check_cache:commands.append([sys.executable,str(ROOT/'scripts/model_prompt_cache_probe.py')])
            for command in commands:
                client=subprocess.Popen([*prefix,*command],cwd=ROOT,env={**environment,**proxy},stdout=log if capture else None,stderr=log if capture else None)
                try:
                    for _ in range(30):
                        try:
                            result=client.wait(timeout=5);break
                        except subprocess.TimeoutExpired:
                            host.stdin.write('ping\n');host.stdin.flush()
                    else:raise RuntimeError('Actual inference smoke exceeded deadline')
                    if result:raise RuntimeError('Actual inference checks failed')
                finally:
                    if client.poll() is None:client.kill();client.wait()
        finally:
            if client_config.exists():client_config.unlink()
            if host.stdin:host.stdin.close()
            host.wait(timeout=15)
            record=json.loads((live/'process.json').read_text())
            if record['phase']!='stopped':raise RuntimeError('Owned model cleanup is not confirmed')
    if capture:
        body=(live/"host.log").read_bytes()
        if b"PASS real local CPU inference" not in body or b"Reply with exactly the word Orange and nothing else." in body or control_key.strip().encode() in body:
            raise RuntimeError("Missing real local IPC evidence or sensitive data in native output")
        print("PASS checked native diagnostic output after the private socket model request")
    if both_protocols:
        print(json.dumps({"single_host_protocol_test":True,"model_sha256":ready["record"]["model_sha256"],
                          "backend_commit":report["backend_commit"],"shutdown":record["phase"]}),flush=True)
    print('PASS actual pinned CPU model through supervised private IPC; not full Agent, billing, GPU or other-platform certification')
if __name__=='__main__':
    parser=argparse.ArgumentParser()
    parser.add_argument('--asset-root',type=Path,default=PRIVATE)
    parser.add_argument('--check-prompt-cache',action='store_true')
    parser.add_argument('--deny-ip',action='store_true',help="Check actual local inference with only private Unix IPC available")
    parser.add_argument('--both-protocols',action='store_true',help='Check Chat Completions and Responses sequentially through one model process')
    args=parser.parse_args()
    if args.deny_ip:
        from model_ip_capture import capture
        with tempfile.TemporaryDirectory(prefix='orange-local-privacy-',dir='/private/tmp') as temp,capture() as policy:
            main(args.asset_root.resolve(strict=True),Path(temp)/'live',args.check_prompt_cache,policy,args.both_protocols)
        sys.exit(0)
    # Each invocation owns its profile, socket and process. A sibling checkout may share immutable model files.
    if not args.check_prompt_cache and not args.both_protocols and args.asset_root==PRIVATE:
        PRIVATE.mkdir(parents=True,exist_ok=True,mode=0o700)
        with (PRIVATE/'smoke.lock').open('a') as lock:
            fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB);main(PRIVATE,PRIVATE/'live',False)
        sys.exit(0)
    with tempfile.TemporaryDirectory(prefix='oa-model-',dir='/private/tmp' if platform.system()=='Darwin' else None) as temp:
        main(args.asset_root.resolve(),Path(temp)/'live',args.check_prompt_cache,both_protocols=args.both_protocols)
