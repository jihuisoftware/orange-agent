#!/usr/bin/env python3
"""Actual model/browser path using an explicitly selected, independently built Web checkout."""
from acceptance_origins import reserve_origins
from owned_postgres import database
from web_compute_checkout import built_compute_web
import json
import hashlib
import argparse
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
ROOT=Path(__file__).resolve().parents[1]
parser=argparse.ArgumentParser()
parser.add_argument('--web-repo',required=True,type=Path)
parser.add_argument('--node',default=shutil.which('node'))
parser.add_argument('--team-text',action='store_true',help='Exercise an assigned member budget and assert separate personal and team settlement')
parser.add_argument('--database-url-file',type=Path,default=ROOT/'.local/database-url',help='Loopback PostgreSQL instance for the isolated team qualification')
parser.add_argument("--privacy-capture",action="store_true",help="Check actual browser egress and content-minimized API diagnostics during the CPU job")
parser.add_argument("--installed-platform-bin",type=Path,help="Verified extracted binaries for the privacy acceptance")
parser.add_argument("--observe-text-latency",action="store_true",help="Observe real Worker text arrival through the content-free host event")
parser.add_argument("--bound-placement",action="store_true",help="Require a region and maximum spend, then restore the exact quote before submission")
parser.add_argument("--admission-backoff",action="store_true",help="Require an actual quota refusal and explicit retry of the same original request")
parser.add_argument("--npm-cache",type=Path,help="Override the offline npm cache for the explicitly selected Web source")
parser.add_argument("--prepare-web-only",action="store_true",help="Build and verify only the private Web site, without starting a model or database")
args=parser.parse_args()
if args.prepare_web_only and any((args.team_text,args.admission_backoff,args.privacy_capture,args.installed_platform_bin)):parser.error("Choose build-only or a live compute check")
if args.observe_text_latency and not args.privacy_capture:parser.error("--observe-text-latency requires --privacy-capture")
if args.installed_platform_bin and not args.privacy_capture:parser.error("Use the installed platform option with --privacy-capture")
port=int(os.environ.get('ORANGE_WEB_COMPUTE_QA_PORT','43127'))
if port not in (43127,43128):raise SystemExit('Private compute QA origin required')
if not args.node or subprocess.check_output([args.node,'--version'],text=True).strip()!='v22.23.2':raise SystemExit('Pinned Node22.23.2 required')
def exercise(web):
    reserve_origins(port)
    driver=web/'apps/web/scripts/real-compute-driver.mjs'
    with socket.socket() as probe:
        if probe.connect_ex(('127.0.0.1',port))==0:raise SystemExit(f'Isolated browser port {port} occupied; do not replace an unknown process')
    subprocess.run([sys.executable,web/'scripts/local-tls.py'],cwd=web,check=True)
    env=os.environ.copy()
    if env.get('ORANGE_CLOUD_MODEL_BROWSER'):
        # Serve the same private clean build used by the primary compute browser.
        named=Path(env['ORANGE_CLOUD_MODEL_BROWSER']).name
        if named=='real-cloud-model.mjs':
            env['ORANGE_CLOUD_MODEL_BROWSER']=str(web/'apps/web/scripts'/named)
    env.pop('ORANGE_TEST_BOUND_WEB_PLACEMENT',None)
    env.pop('ORANGE_TEST_BROWSER_JOB_LIMIT',None)
    if args.admission_backoff:env['ORANGE_TEST_BROWSER_JOB_LIMIT']='1'
    if args.bound_placement:env['ORANGE_TEST_BOUND_WEB_PLACEMENT']='jp'
    env.pop('ORANGE_TEST_STREAM_TIMING',None)
    if args.observe_text_latency:env['ORANGE_TEST_STREAM_TIMING']='1'
    env.pop('ORANGE_TEST_PRIVACY_EGRESS',None)
    if args.privacy_capture:env['ORANGE_TEST_PRIVACY_EGRESS']='1'
    env.pop('ORANGE_TEAM_TEXT_BROWSER',None)
    if args.team_text:env['ORANGE_TEAM_TEXT_BROWSER']='1'
    env.pop('ORANGE_WITHDRAW_TESTS',None)
    env.pop('ORANGE_QUEUE_EXPIRY_TESTS',None)
    for flag in ['ORANGE_REAL_WORKER_PROFILE','ORANGE_WORKER_HOST_TESTS','ORANGE_PRICED_WORKER_TESTS','ORANGE_WORKER_OUTPUT_TESTS','ORANGE_WORKER_RENEWAL_TESTS','ORANGE_CLEANUP_PROTOCOL_TESTS','ORANGE_CLEANUP_REAL_TESTS','ORANGE_CANCEL_PROTOCOL_TESTS','ORANGE_CANCEL_REAL_TESTS','ORANGE_JOB_QUERY_TESTS','ORANGE_WEB_COMPUTE_TESTS']:
        env.pop(flag,None)
    evidence_root=ROOT/'.local'
    evidence_root.mkdir(mode=0o700,exist_ok=True)
    evidence=Path(tempfile.mkdtemp(prefix='web-compute-',dir=evidence_root));evidence.chmod(0o700)
    env['ORANGE_WEB_COMPUTE_EVIDENCE_DIR']=str(evidence)
    print('Private generated-test evidence: '+str(evidence.relative_to(ROOT)),flush=True)
    env.update(ORANGE_WEB_COMPUTE_TESTS='1',ORANGE_PRICED_WORKER_TESTS='1',ORANGE_WEB_NODE_BINARY=str(Path(args.node).resolve()),ORANGE_WEB_COMPUTE_DRIVER=str(driver))
    if args.installed_platform_bin:
        env.update(ORANGE_TEST_ISOLATION_PACKAGE_BIN=str(args.installed_platform_bin.resolve(strict=True)),ORANGE_WORKER_HOST_TESTS="1")
    command=[sys.executable,ROOT/'scripts/check-real-worker.py']
    if args.team_text:
        with database(args.database_url_file,'orange_team_text_') as (_,url):
            env['ORANGE_TEST_DATABASE_URL']=url
            subprocess.run(command,cwd=ROOT,env=env,check=True)
        browser=json.loads((evidence/'browser-result.json').read_bytes())
        settlement=json.loads((evidence/'team-text-settlement.json').read_bytes())
        if not browser['team_budget_recovery'] or not settlement['member_personal_wallet_unchanged'] or settlement['job']!=browser['job_id'] or int(settlement['charged_microcredits'])<=0:
            raise RuntimeError('The real team budget and settlement were not verified')
        print(json.dumps(settlement),flush=True)
    else:
        subprocess.run(command,cwd=ROOT,env=env,check=True)
    print('PASS explicit Web checkout with actual owned API/Worker/Counter and Chrome; ephemeral session/price/enrollment fixtures, no payment or production certification')

    if args.privacy_capture:
        receipt=json.loads((evidence/"privacy-boundaries.json").read_bytes())
        if receipt.get("reserve_and_settlement_facts_joined") is not True:
            raise RuntimeError("Missing persisted financial correlation")
        if not receipt["metrics_checked"] or not receipt["outbox_checked"] or receipt["browser"]["canaryMatches"]!=0 or receipt["browser"]["blockedDestinations"]!=0 or not receipt["browser"]["positiveControl"] or min(receipt["http_events"],receipt["assignment_events"])<=0:
            raise RuntimeError("Incomplete privacy evidence")
        if args.observe_text_latency:
            timing=receipt["stream_timing"]
            if set(timing)!={"complete_us","first_visible_text_us"} or not 0<timing["first_visible_text_us"]<=timing["complete_us"]:
                raise RuntimeError("Missing validated local text timing")
            print(json.dumps({"observed_text_timing":timing}),flush=True)
        site=env.get("ORANGE_WEB_COMPUTE_STATIC_SITE")
        if site and receipt["browser"].get("installedIndexSha256")!=hashlib.sha256((Path(site)/"index.html").read_bytes()).hexdigest():
            raise RuntimeError("Capture did not observe the checked installed frontend")
        print("PASS verified browser and service privacy counters",flush=True)

    if args.bound_placement:
        evidence_row=json.loads((evidence/"bound-placement.json").read_bytes())
        assert evidence_row["region"]=="jp" and evidence_row["cap"]==1000 and 0<evidence_row["actual_charge"]<=evidence_row["quoted_max"]<=1000
        assert evidence_row["pins_after_cleanup"]==0 and evidence_row["browser_recovered_original"] is True
        print(json.dumps({"verified_browser_placement":evidence_row}),flush=True)

with built_compute_web(args.web_repo,Path(args.node).resolve(strict=True),args.npm_cache) as (web,prepared):
    print(json.dumps(prepared),flush=True)
    if not args.prepare_web_only:exercise(web)
