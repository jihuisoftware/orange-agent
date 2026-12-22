#!/usr/bin/env python3
"""Real fixed-model product path with an explicit temporary test weight payload.

A private checkout holds the temporary test weight and all generated build outputs.
"""
import argparse
import fcntl
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import tarfile
import re
from environment import ROOT,tool_environment
from model_bundle import STAGED,digest,regular,verify_bundle

def private_checkout(destination,commit=None):
    # Copy only build inputs from the current checkout. Keep the SDK and offline package cache,
    # but give Flutter hooks, Cargo native-assets outputs, model fixtures and Xcode their own roots.
    if commit is not None and not re.fullmatch(r"[0-9a-f]{40}",commit):raise ValueError("Expected a full desktop source commit")
    pinned=(ROOT/'config/runtime.lock.json').read_bytes() if commit is None else subprocess.check_output(["git","show",commit+":config/runtime.lock.json"],cwd=ROOT)
    pin=json.loads(pinned)['vendor_directory']
    inputs=['Cargo.toml','Cargo.lock','config','crates/desktop-bridge','apps/desktop','scripts',pin]
    destination.mkdir()
    if commit is not None:
        with tempfile.TemporaryFile() as archive:
            subprocess.run(["git","archive","--format=tar",commit,"--",*inputs],cwd=ROOT,stdout=archive,check=True)
            archive.seek(0)
            with tarfile.open(fileobj=archive) as source:
                if any(not (m.isdir() or m.isfile()) for m in source):
                    raise ValueError("Unsupported immutable desktop archive entry")
                source.extractall(destination,filter="data")
        print(json.dumps({"desktop_model_checkout":commit,"runtime":json.loads(pinned)["origin_commit"]}),flush=True)
    else:
        names=subprocess.check_output(['git','ls-files','-z','--cached','--others','--exclude-standard','--',*inputs],cwd=ROOT).split(b'\0')
        for name in filter(None,names):
            relative=Path(os.fsdecode(name));source=ROOT/relative
            if relative.is_absolute() or '..' in relative.parts:raise ValueError('Invalid checkout member')
            if source.is_symlink():raise ValueError('Linked local build input: '+str(relative))
            if not source.exists():continue  # Respect working-tree deletions.
            if not source.is_file():raise ValueError('Unexpected non-file build input: '+str(relative))
            target=destination/relative;target.parent.mkdir(parents=True,exist_ok=True)
            shutil.copy2(source,target)
    local=destination/'.local';local.mkdir(mode=0o700)
    for name in ('tools','toolchains','pub-cache'):
        (local/name).symlink_to((ROOT/'.local'/name).resolve(strict=True))
    return destination/'apps/desktop',local/'model-bundle'

def main():
    parser=argparse.ArgumentParser();parser.add_argument('--model',type=Path)
    parser.add_argument('--ui-search-only',action='store_true',help='Target only the real UI search case; does not certify the separate lifecycle case')
    parser.add_argument('--ui-memory-only',action='store_true',help='Verify real packaged model read/write and explicit memory approval')
    parser.add_argument('--download-only',action='store_true',help='Verify local consent, cancellation and the pinned download API using preverified cache content')
    parser.add_argument('--live-download',action='store_true',help='Also fetch the fixed public GGUF to an empty disposable cache')
    parser.add_argument('--skills-only',action='store_true',help='Verify actual native template enablement, execution and source references')
    parser.add_argument("--checkpoint-ui",action="store_true",help="Drive saved checkpoints, stale-parent refusal and real model/tool transitions on macOS")
    parser.add_argument("--schedule-ui",action="store_true",help="Also execute a real, explicitly enabled foreground summary across panel recreation")
    parser.add_argument("--summary-only",action="store_true",help="Run just the native real-clock summary and stopped-model history case")
    parser.add_argument("--source-commit",help="Build only the named local Git object")
    parser.add_argument("--txt-ui",action="store_true",help="Exercise two independent TXT approvals before ordered quotation")
    parser.add_argument('--coder',type=Path,help='Pinned 0.5B Coder GGUF for --txt-ui or --studio-switch')
    parser.add_argument('--automation-ui',action='store_true',help='Validate local skills and then a real timer in isolated workspaces')
    parser.add_argument('--references-only',action='store_true',help='Validate two project sources using the actual macOS model service')
    parser.add_argument('--studio-switch',action='store_true',help='Verify isolated Studio sessions across both pinned local models')
    parser.add_argument('--first-local',action='store_true',help='Fresh private profile, local GGUF picker fixture and first workbench reply')
    args=parser.parse_args()
    if args.first_local and (not args.model or args.coder or any(
            value is True for name,value in vars(args).items() if name != 'first_local')):
        parser.error('First local task requires only the locked general 0.5B model')
    if args.studio_switch and (not args.model or not args.coder or any(
            value is True for name,value in vars(args).items() if name != 'studio_switch')):
        parser.error('Studio switching requires both local model files and no other test mode')
    if args.references_only and (not args.model or any((args.automation_ui,args.coder,args.txt_ui,args.summary_only,args.checkpoint_ui,args.schedule_ui,args.skills_only,args.ui_search_only,args.ui_memory_only,args.download_only,args.live_download))):
        parser.error('Reference checks require only the locked local model')
    if args.automation_ui and (not args.model or digest(args.model)!="74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db" or any((args.txt_ui,args.coder,args.summary_only,args.checkpoint_ui,args.schedule_ui,args.skills_only,args.ui_search_only,args.ui_memory_only,args.download_only,args.live_download))):
        parser.error('Automation requires only the fixed general 0.5B fixture')
    if args.coder:
        regular(args.coder)
        if not (args.txt_ui or args.studio_switch) or args.coder.stat().st_size!=491400064 or digest(args.coder)!='1d9614638d18024d0fbb36575a15f1302a3adf044df10345688ec4f6e1c4ff32':
            parser.error("Use the exact local 0.5B Coder fixture with --txt-ui or --studio-switch")
    if args.txt_ui and (not args.model or digest(args.model)!="74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db" or any((args.summary_only,args.checkpoint_ui,args.schedule_ui,args.skills_only,args.ui_search_only,args.ui_memory_only,args.download_only,args.live_download))):
        parser.error("The TXT window requires just the pinned 0.5B model")
    if args.summary_only and (not args.model or digest(args.model)!="74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db" or any((args.checkpoint_ui,args.schedule_ui,args.skills_only,args.ui_search_only,args.ui_memory_only,args.download_only,args.live_download))):
        parser.error("The standalone scheduled summary requires just the fixed 0.5B model")
    if args.schedule_ui and not args.checkpoint_ui:parser.error("--schedule-ui requires --checkpoint-ui")
    if args.checkpoint_ui and (not args.model or digest(args.model)!="74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db"):
        parser.error("The desktop checkpoint test requires the pinned 0.5B GGUF")
    if args.checkpoint_ui and any((args.skills_only,args.ui_search_only,args.ui_memory_only,args.download_only,args.live_download)):
        parser.error("Choose one bounded checkpoint acceptance")
    if args.skills_only and (args.ui_search_only or args.ui_memory_only or args.download_only):parser.error('Choose one targeted scenario')
    if args.live_download and not args.download_only:parser.error('--live-download requires --download-only')
    if args.download_only and (args.ui_search_only or args.ui_memory_only):parser.error('Choose one targeted scenario')
    if args.ui_search_only and args.ui_memory_only:parser.error('Choose one targeted scenario')
    original=verify_bundle(STAGED)
    if not args.live_download:
        if not args.model:parser.error('A fixed model fixture is required for offline tests')
        regular(args.model)
        if args.model.stat().st_size!=original['model']['bytes'] or digest(args.model)!=original['model']['sha256']:
            raise RuntimeError('Explicit fixed test model differs from catalog')
    environment,tools=tool_environment()
    with tempfile.TemporaryDirectory(prefix='oa-model-ui-',dir='/private/tmp' if sys.platform=='darwin' else None) as temporary:
        app,fixture=private_checkout(Path(temporary)/'source',args.source_commit)
        shutil.copytree(STAGED,fixture)
        if not args.live_download:
            shutil.copyfile(args.model,fixture/'test-model.gguf')
            manifest=json.loads((fixture/'manifest.json').read_text())
            manifest['test_model_included']=True
            manifest['files']['test-model.gguf']={'sha256':original['model']['sha256'],'bytes':original['model']['bytes'],'executable':False}
            if args.coder:
                shutil.copyfile(args.coder,fixture/'test-coder.gguf')
                manifest['files']['test-coder.gguf']={'sha256':digest(args.coder),'bytes':491400064,'executable':False}
            (fixture/'manifest.json').write_text(json.dumps(manifest,indent=2)+'\n')
        verify_bundle(fixture)
        subprocess.run([tools['flutter'],'--suppress-analytics','pub','get','--offline','--enforce-lockfile'],cwd=app,env=environment,check=True)
        command=[str(tools['flutter']),'--suppress-analytics','test','integration_test/managed_model_test.dart','-d','macos','--no-pub']
        if args.schedule_ui:command.append("--dart-define=ORANGE_LOCAL_SCHEDULE_UI=true")
        if args.first_local:
            from managed_window_execution import prepare,command as run_window
            prepare(tools['flutter'],app,environment,original['runtime_commit'])
            command[3]='integration_test/first_local_task_test.dart'
            observed=run_window(command,app,environment,900)
            if not all(marker in observed for marker in (
                'FIRST_LOCAL import=true start=true reply=true workspaces=0',
                'FIRST_REOPEN dismissed=true turns=1 autoStart=false',
                'FIRST_QUICK_START ready=true draftKept=true autoSend=false',
                'DORMANT_FOLDER ready=true locked=true unchanged=true',
                'All tests passed!')):
                raise RuntimeError('Incomplete first local task acceptance')
        elif args.studio_switch:
            from managed_window_execution import prepare,command as run_window
            prepare(tools['flutter'],app,environment,original['runtime_commit'])
            command[3]='integration_test/studio_switch_test.dart'
            observed=run_window(command,app,environment,900)
            if not all(marker in observed for marker in (
                'SETUP_MODELS installed=false unchanged=true started=false',
                'SETUP_MODELS installed=true unchanged=true started=false',
                'STUDIO_SWITCH original=true fresh=true isolated=true toolsDenied=true',
                'STUDIO_TICKET replayDenied=true journalUnchanged=true',
                'STUDIO_SOURCES firstEditBound=true draftBound=true referencesDenied=true',
                'STUDIO_RETURN unchanged=true budgetDenied=true revoked=true stopped=true',
                'All tests passed!')):
                raise RuntimeError('Incomplete native switching acceptance')
        elif args.references_only:
            from managed_window_execution import prepare,command as run_window
            prepare(tools['flutter'],app,environment,original['runtime_commit'])
            command[3]='integration_test/managed_references_test.dart'
            observed=run_window(command,app,environment,900)
            if not all(marker in observed for marker in ['REFERENCES_NATIVE managed=true inputs=2 answer=true changedRejected=true saved=0 stopped=true','All tests passed!']):
                raise RuntimeError('Native reference acceptance incomplete')
        elif args.automation_ui:
            from managed_window_execution import prepare,command as run_window
            prepare(tools['flutter'],app,environment,original['runtime_commit'])
            for name,markers in [('local_skills',('"reviewCancelInstallRunUninstall":true','"nativeSkillSummary":true','"verifiedFileReference":true')),
                ('managed_summary',('DESKTOP_SCHEDULE_RECEIPT restoredUtc=true sameRun=true readInvocations=1 modelStopped=true',
                    'DESKTOP_LOCAL_SUMMARY realTimer=true committedCalls=1 restoredPanel=true withdrawn=true','SUMMARY_RESTART withdrawalEnforced=true'))]:
                command[3]='integration_test/'+name+'_test.dart'
                observed=run_window(command,app,environment,540)
                if not all(marker in observed for marker in (*markers,'All tests passed!')):
                    raise RuntimeError('Incomplete native acceptance for '+name)
        elif args.txt_ui:
            from managed_window_execution import prepare,command as run_window
            prepare(tools['flutter'],app,environment,original['runtime_commit'])
            if args.coder:command.append('--dart-define=ORANGE_CODER_UI=true')
            observed=run_window([*command,'--dart-define=ORANGE_TXT_UI=true','--plain-name','ordered file quotation in a fresh managed model window'],app,environment,900)
            if args.coder and 'MODEL_SWITCH localOnly=true differentDigest=true toolsDenied=true txtMatched=true switchBack=true' not in observed:
                raise RuntimeError("Second model switch evidence missing")
            if not all(m in observed for m in ('TXT_UI declined=true approvals=2 sourceMatched=true restored=true erased=true selector=fixture','"actualOrderedQuote":true','"modelStopped":true','All tests passed!')):
                raise RuntimeError("Missing TXT approval, source, cleanup or quote evidence")
        elif args.summary_only:
            command[3]="integration_test/managed_summary_test.dart"
            result=subprocess.run(command,cwd=app,env=environment,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,timeout=900)
            print(result.stdout,flush=True);result.check_returncode()
            markers=("DESKTOP_SCHEDULE_RECEIPT restoredUtc=true sameRun=true readInvocations=1 modelStopped=true",
                     "DESKTOP_LOCAL_SUMMARY realTimer=true committedCalls=1 restoredPanel=true withdrawn=true","SUMMARY_RESTART withdrawalEnforced=true","All tests passed!")
            if not all(marker in result.stdout for marker in markers):raise RuntimeError("Incomplete standalone native summary coverage")
        elif args.checkpoint_ui:
            command+=['--dart-define=ORANGE_CHECKPOINT_UI=true','--plain-name','actual packaged model installs, survives idle heartbeat, fences instance stop and restores completed command history']
            result=subprocess.run(command,cwd=app,env=environment,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,timeout=900)
            print(result.stdout,end='',flush=True);result.check_returncode()
            if ('DESKTOP_CHECKPOINT_MODEL {"depth":5,"approvals":1,"readOnce":true,"staleParentRejected":true}' not in result.stdout
                or 'CHECKPOINT_HISTORY_WINDOW anchoredPages=2 originalReceipt=true readOnly=true' not in result.stdout
                or 'FORK_FAMILY_WINDOW reviewedDepth=2 lifetime=8 occupied=4 allocatedChild=1' not in result.stdout
                or 'CHECKPOINT_FORK_WINDOW historicalSource=true allocatedSteps=4 allocatedCalls=3 childReady=true modelCallsOnCreation=0' not in result.stdout
                or 'DESKTOP_CHECKPOINT_REOPEN originalHead=true explicitAccess=true' not in result.stdout or 'All tests passed!' not in result.stdout):
                raise RuntimeError("Native checkpoint lifecycle was not observed")
            if args.schedule_ui and "DESKTOP_SCHEDULE_RECEIPT restoredUtc=true sameRun=true readInvocations=1 modelStopped=true" not in result.stdout:
                raise RuntimeError("Missing actual stopped-model receipt restoration")
            if args.schedule_ui and "DESKTOP_LOCAL_SUMMARY realTimer=true committedCalls=1 restoredPanel=true withdrawn=true" not in result.stdout:raise RuntimeError("Real desktop scheduled summary was not observed")
        elif args.skills_only:
            command[3]='integration_test/local_skills_test.dart'
            result=subprocess.run(command,cwd=app,env=environment,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,timeout=900)
            print(result.stdout,end='',flush=True);result.check_returncode()
            if '"reviewCancelInstallRunUninstall":true' not in result.stdout or '"nativeSkillSummary":true' not in result.stdout or '"verifiedFileReference":true' not in result.stdout or 'All tests passed!' not in result.stdout:
                raise RuntimeError('The native desktop template acceptance did not complete')
        elif args.download_only:
            command[3]='integration_test/model_download_test.dart'
            if args.live_download:command.append('--dart-define=ORANGE_TEST_LIVE_DOWNLOAD=true')
            result=subprocess.run(command,cwd=app,env=environment,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,timeout=1600)
            print(result.stdout,end='',flush=True);result.check_returncode()
            check='"liveDownload":true' if args.live_download else '"liveDownload":false'
            if check not in result.stdout or 'All tests passed!' not in result.stdout:raise RuntimeError('Required native download test did not finish')
        elif args.ui_memory_only:
            from managed_window_execution import prepare,command as run_window
            command[3]='integration_test/managed_task_memory_test.dart'
            prepare(tools['flutter'],app,environment,original['runtime_commit'])
            observed=run_window(command,app,environment,600)
            if not all(marker in observed for marker in ('"actualModelRead":true','"actualModelWrite":true','"sourceWithdrawn":true','"readApprovals":1','"writeApprovals":1','All tests passed!')):
                raise RuntimeError('Packaged model memory verification did not finish')
        elif args.ui_search_only:
            from managed_window_execution import prepare,command as run_window
            prepare(tools['flutter'],app,environment,original['runtime_commit'])
            isolated=run_window([*command,'--plain-name','ordered file quotation in a fresh managed model window'],app,environment,900)
            if not all(m in isolated for m in ('"actualOrderedQuote":true','"quoteFromFreshWorkspace":true','"orderedQuoteApprovedPaths":2','All tests passed!')):
                raise RuntimeError('Independent ordered quotation did not complete')
            command+=['--plain-name','production model buttons import and start a real packaged model before explicit Agent tool approval']
            observed=run_window(command,app,environment,900)
            if not all(marker in observed for marker in ('READ_ONLY_RECEIPTS checks=2 sameRevision=true sameTool=true','HISTORY_LOOKUP originalRun=true appliedOnce=true','"actualOrderedQuote":true','"orderedQuoteApprovedPaths":2','"actualTextSearch":true','"deletedSearchSourceCleared":true','"queuedInputAppliedNextStep":true','"pauseConfirmedBeforeTool":true','"emptyNextToolView":true','All tests passed!')):
                raise RuntimeError('Actual UI search/deletion acceptance did not run to completion')
        else:
            subprocess.run(command,cwd=app,env=environment,check=True,timeout=900)
    if args.first_local:
        print("PASS native first local task and fresh host reopen, general 0.5B, file selector fixture")
    elif args.studio_switch:
        print("PASS native Studio switching between general and Coder 0.5B, scoped history, approval and revocation")
    elif args.references_only:
        print("PASS private managed 0.5B reference integration and stale input refusal")
    elif args.automation_ui:
        print("PASS native skills, selected sources, one scheduled model call, history and withdrawal")
    elif args.txt_ui:
        print("PASS macOS Flutter local TXT with two 0.5B approvals and verified source, selector fixture",flush=True)
    elif args.summary_only:
        print("PASS standalone foreground summary with 0.5B, stopped-model history and restart fence",flush=True)
    elif args.checkpoint_ui:
        print("PASS native checkpoint UI with a 0.5B model, one approved file read and durable original head",flush=True)
    elif args.skills_only:
        print("PASS real macOS Flutter template selection, activation, scoped inference, read approval and checked local source",flush=True)
    elif args.download_only:
        print('PASS reviewed original model, isolated desktop state and native verified cache',flush=True)
    elif args.ui_memory_only:
        print('PASS real packaged CPU inference, separate memory read/write approvals, SQLite commit and parent withdrawal')
    elif args.ui_search_only:
        print('PASS actual packaged model UI read/text-search approval and source-deletion clearing; explicit owned selector fixtures. Separate lifecycle/35-second heartbeat case was not run by this targeted invocation')
    else:
        print('PASS actual packaged sandbox model import/start/35-second idle heartbeat and product UI approved file/text search with deleted-source clearing, instance fencing, Host-close cleanup, durable replay/cancel and unowned-process refusal. Native picker selections are explicit fixtures; no production signing, orphan reconciliation or broad hardware certificate')

if __name__=='__main__':
    path=ROOT/'.local/model-bundle.lock'
    fd=os.open(path,os.O_CREAT|os.O_RDWR|os.O_NOFOLLOW,0o600)
    with os.fdopen(fd,'a') as guard:
        if os.fstat(guard.fileno()).st_nlink!=1:raise RuntimeError('Linked bundle lock')
        fcntl.flock(guard,fcntl.LOCK_EX|fcntl.LOCK_NB);main()
