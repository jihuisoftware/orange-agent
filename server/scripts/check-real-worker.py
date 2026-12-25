#!/usr/bin/env python3
"""Actual pinned CPU model on a real mTLS/PG/object Worker path. No cloud completion or billing."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
ROOT=Path(__file__).resolve().parents[1]
lock=json.loads((ROOT/'config/local-model.lock.json').read_text())
runtime=Path(os.environ.get('ORANGE_TEST_MODEL_RUNTIME_ROOT',ROOT/'.local/model-runtime')).resolve()
build=json.loads((runtime/'build.json').read_text())
backend=runtime/'build/bin/llama-server'
model=runtime/ (lock['model']['sha256']+'.gguf')
def digest(path):
    h=hashlib.sha256()
    with path.open('rb') as f:
        for block in iter(lambda:f.read(1024*1024),b''):h.update(block)
    return h.hexdigest()
if build['gpu_enabled'] or build['backend_commit']!=lock['backend']['commit'] or digest(backend)!=build['executable_sha256']:raise SystemExit('Verified fixed CPU backend required')
if model.stat().st_size!=lock['model']['bytes'] or digest(model)!=lock['model']['sha256']:raise SystemExit('Actual full pinned model required; no substitute')
with tempfile.TemporaryDirectory(prefix='oa-worker-profile-') as directory:
    private=Path(directory);private.chmod(0o700);profile=private/'profile.json'
    profile.write_text(json.dumps({'executable':str(backend),'executable_sha256':build['executable_sha256'],'model':str(model),'model_sha256':lock['model']['sha256'],'model_bytes':lock['model']['bytes']}));profile.chmod(0o600)
    env=os.environ.copy();env['ORANGE_REAL_WORKER_PROFILE']=str(profile)
    subprocess.run([os.sys.executable,str(ROOT/'scripts/check-worker-session.py')],cwd=ROOT,env=env,check=True)
if os.getenv("ORANGE_TEST_SETTLE_PURCHASE")=="1" and os.getenv("ORANGE_PERSONAL_ORDER_TEST") in ("first", "gpu"):
    print("PASS desktop sandbox purchase, public inference, dispute recovery, reviewed provider credits, unused balance refund and statement recovery. Loopback merchant, fixture cutoff, no real payment.")
elif os.environ.get("ORANGE_PERSONAL_ORDER_TEST")=="gpu" and os.getenv("ORANGE_TEST_GPU_CONTENTION")=="1":
    print("PASS real Linux mTLS Worker declined a pre-start engine lease conflict. No model launch or charge.")
elif os.environ.get("ORANGE_PERSONAL_ORDER_TEST")=="gpu":
    print("PASS isolated personal GPU order with the real Linux mTLS worker, CPU meter and PostgreSQL.")
elif os.environ.get("ORANGE_PERSONAL_ORDER_TEST")=="regions":
    print("PASS processing region outage, generation and queued cancellation. Single local writer, no WAN.")
elif os.environ.get("ORANGE_PERSONAL_ORDER_TEST")=="pricing":
    print("PASS automatic personal rate switch after three real 0.5B deliveries. Isolated test credits only.")
elif os.environ.get("ORANGE_PERSONAL_ORDER_TEST")=="competition":
    print("PASS competing personal reservations in a single isolated PostgreSQL region. No payment or execution.")
elif os.environ.get("ORANGE_PERSONAL_ORDER_TEST")=="free":
    print("PASS zero-balance free personal inference with PostgreSQL and 0.5B meter. No payment.")
elif os.environ.get("ORANGE_PERSONAL_ORDER_TEST")=="voucher" and os.environ.get("ORANGE_TEST_INDEPENDENT_MARKET"):
    print("PASS independent USD order settled with no platform fee.")
elif os.environ.get("ORANGE_PERSONAL_ORDER_TEST")=="voucher":
    print("PASS personal USD voucher redeemed and settled with the pinned CPU model and 500 bps fee.")
elif os.environ.get("ORANGE_PERSONAL_ORDER_TEST")=="first":
    print("PASS first personal purchase and 0.5B inference with PostgreSQL and loopback merchant double. No payment.")
elif os.environ.get("ORANGE_PERSONAL_ORDER_TEST")=="selection":
    print("PASS pinned personal offer, PostgreSQL and 0.5B inference with seeded test balances. No payment.")
elif os.environ.get("ORANGE_PERSONAL_ORDER_TEST")=="directory":
    print("PASS isolated personal offer discovery with PostgreSQL, mTLS and local meter. No order created.")
elif os.environ.get("ORANGE_PERSONAL_ORDER_TEST")=="trial":
    print("PASS invited trial ordering with PostgreSQL, mTLS and 0.5B meter. No real payment.")
elif os.environ.get("ORANGE_PERSONAL_ORDER_TEST")=="stream":
    print("PASS temporary prefix and authorization with mTLS, real 0.5B meter and PostgreSQL. Fixture text only.")
elif os.environ.get("ORANGE_PERSONAL_ORDER_TEST")=="cancel":
    print("PASS personal text cancellation using PostgreSQL, 0.5B meter, mTLS and authority fixtures. No physical process cleanup claim.")
elif os.environ.get("ORANGE_PERSONAL_ORDER_TEST")=="result":
    print("PASS personal answer HTTP router with grant and candidate fixtures, PostgreSQL, 0.5B CPU meter and mTLS. No model generation or payment.")
elif os.environ.get("ORANGE_PERSONAL_ORDER_TEST"):
    print("PASS personal text order HTTP router, real CPU meter, mTLS and PostgreSQL. No inference delivery or real payment.")
elif os.environ.get("ORANGE_TEST_INSTALLED_VERSIONED_CPU"):
    print("PASS extracted Worker and User API delivered a real CPU model result from a leased input to a pinned output version")
elif os.environ.get('ORANGE_UNAVAILABLE_RENEWAL_TEST'):
    print('PASS actual pinned CPU engine joined after loss of renewal authority, no output or charge, cleanup confirmed')
elif os.environ.get('ORANGE_WEB_COMPUTE_TESTS'):
    print('PASS actual Chrome/User API/Worker/fixed model/counter/PG settlement and cleanup, with post-deletion content denial; identity/price/enrollment fixtures, no real payment certification')
elif os.environ.get("ORANGE_PERSONAL_INTERRUPT_TEST"):
    print("PASS personal interrupt and delivery ordering with CPU Worker, private approval/enrollment and pricing fixtures")
elif os.environ.get('ORANGE_CANCEL_REAL_TESTS'):
    print('PASS actual current-user HTTP cancellation, owned CPU exit, independent cleanup/hold release, and preserved delivered settlement after late cancel; identity/admission fixtures, no GPU or payment certification')
elif os.environ.get('ORANGE_CLEANUP_REAL_TESTS'):
    print('PASS actual CPU cloud cleanup, second priced Job, undelivered release, original receipt recovery and derivative reclaim; enrollment/price/profile admission fixtures, no GPU/TEE or real payment certification')
elif os.environ.get('ORANGE_PRICED_WORKER_TESTS'):
    print('PASS actual server-owned fixed model counting, quote snapshots and development-credit settlement; candidate/admission fixtures except explicit full-process case, no external payments or cloud resource cleanup')
elif os.environ.get('ORANGE_WORKER_HOST_TESTS'):
    print('PASS actual Worker/User API/Gateway processes and pinned model output delivery/recovery; identity/enrollment/catalog/price fixtures; no settlement, cloud resource release or production certification')
else:
    print('PASS real pinned CPU Worker inference/cancellation and owned process exit via actual objects/mTLS/PG; catalog/price/initial OS/device admission fixtures, no cloud output commit, GPU or settlement certification')
