#!/usr/bin/env python3.12
"""Check one immutable Mac candidate. Never install it or use a real profile."""
import argparse
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess as sp
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
DESK = ROOT / 'apps/desktop'
OUT = ROOT / '.local/releases'
sys.path.insert(0, str(ROOT / 'scripts'))
from personal_version import desktop_version

VERSION = desktop_version()
SERIES = 'v' + VERSION.split('+')[0]
EVIDENCE = ROOT / 'services_plan/execution/evidence' / (SERIES + '-personal')
NODE = '0c16ca381ee381cb7e9df1d0750bd0bf8f3d9241e887a668bb11548212edead4'
COORDINATOR = '3582f945f389bcc9e2a80ac6df97e850617231c9e7687b4768d4d9d5e800404e'
LIVE = ('repair','digests','network')
MODEL = '02d45dc1cf451ba2475ac33b301c2dd8f985abe4c182ce04a1f2f5bf0260278d'


def require(ok, reason):
    if not ok:
        raise ValueError(reason)


def sha(path):
    require(path.is_file() and not path.is_symlink(), 'Expected a regular file: '+path.name)
    with path.open('rb') as stream:
        return hashlib.file_digest(stream,'sha256').hexdigest()


def git(*args):
    return sp.check_output(['git',*args],cwd=ROOT,text=True).strip()


def source():
    areas = ['apps/desktop','core','network','services','server','engines','Cargo.lock','Cargo.toml','scripts/check_agent_adapter.py',
             'scripts/package_personal_mac.py','scripts/check_personal_candidate.py','scripts/personal_platform.py',
             'scripts/personal_version.py']
    require(not git('status','--porcelain','--',*areas),'Commit all candidate inputs before verification')
    return git('rev-parse','HEAD')


def authorise(receipt_pin):
    require(re.fullmatch('[a-f0-9]{64}',receipt_pin),'Supply the exact local packaging receipt SHA-256')
    label = 'Orange-Agent-' + VERSION.replace('+','-') + '-macOS-arm64-'
    receipt, = [p for p in OUT.glob(label+'*.json') if sha(p)==receipt_pin]
    payload=receipt.read_bytes()
    require(hashlib.sha256(payload).hexdigest()==receipt_pin,'Receipt changed')
    meta=json.loads(payload)
    require(meta['commit']==source() and meta['development_only'] is True and
            meta['weights_included'] is False and not meta['independent_clean_install'],
            'Wrong source, scope or install assertion')
    require(meta['version']==VERSION and receipt.stem==label+meta['commit'][:8],
            'Wrong candidate version')
    image=receipt.with_suffix('.dmg')
    require(sha(image)==meta['sha256'] and image.stat().st_size==meta['bytes'],'Image mismatch')
    return meta,image


@contextmanager
def inspect(meta,image):
    # The disk image remains read-only. The three external programs are
    # selected from that image instead of the development build directory.
    with tempfile.TemporaryDirectory(prefix='orange-rc-',dir='/private/tmp') as folder:
        volume=Path(folder)/'mount'
        volume.mkdir()
        sp.run(['hdiutil','attach','-quiet','-readonly','-nobrowse','-noautoopen','-mountpoint',volume,image],
               check=True,timeout=120)
        try:
            app=volume/'Orange Agent.app'
            bridge=app/'Contents/Frameworks/orange_desktop_bridge.framework/Versions/A/orange_desktop_bridge'
            service=volume/'Orange-Service'
            daemon=service/'orange-agentd'
            project=volume/'Orange-Project'
            runner=project/'orange-project'
            tools=volume/'Orange-Tools'
            for binary in [app,daemon,runner]:
                sp.run(['codesign','--verify','--strict','--deep',binary],timeout=80,check=True)
            require(meta['verification']['sandboxed'] and meta['verification']['local_signature_verified'],
                    'No app sandbox or development signature')
            engine=sha(app/'Contents/Helpers/codex')
            policy=(ROOT/'core/agent-adapter/src/profile.toml').read_bytes()
            profile='codex.text.v1.'+hashlib.sha256(engine.encode()+policy).hexdigest()
            require(engine==meta['engine']['sha256'] and meta['verification']['engine_profile']==profile,
                    'Embedded Codex pin does not match the sandbox probe')
            require(sha(daemon)==meta['service']['sha256'] and not meta['service']['installed'],'Service changed')
            require(sha(project/'PROGRAMS.sha256')==meta['project']['OrangeProjectManifest'] and
                    sha(project/'Orange-Project.command')==meta['project']['OrangeProjectLauncher'],'Project kit changed')
            sp.run(['shasum','-a','256','-c','PROGRAMS.sha256'],check=True,cwd=project,stdout=sp.DEVNULL)
            require(set(meta['tools'])=={'Orange-Tools.command','orange-tools.py'} and
                    all(sha(tools/name)==value==sha(DESK/'scripts'/name) for name,value in meta['tools'].items()),
                    'Companion differs from tested source')
            platform=meta['platform']
            archive=volume/'Orange-Platform'/platform['archive']
            require(archive.parent==volume/'Orange-Platform' and sha(archive)==platform['sha256'] and
                    platform['sha256']==meta['verification']['worker_pin']['archive_sha256'],'Service pairing mismatch')
            yield dict(bridge=bridge,runner=runner,daemon=daemon,platform=archive)
        finally:
            sp.run(['hdiutil','detach',volume],check=True,timeout=120)


def verify_case(case, paths, claim, log):
    cmd=[sys.executable,'-B']
    expected=[]
    cwd=DESK
    if case=='research':
        cwd=DESK/'apps/desktop'
        cmd=['flutter','--no-version-check','--suppress-analytics','test','--no-pub','--concurrency=1',
             '--reporter','expanded','acceptance/session_delivery_test.dart','test/research_comparison_test.dart']
        expected=['DELIVERY reserved_before_write=true lost=true writes=1 restart=true mismatch=denied cross_session=denied revoked=true',
                  'All tests passed!']
    elif case=='continuity':
        cmd+=['scripts/check-delegated-missions.py','--daemon',paths['daemon'],'--desktop','--continuity']
        expected=['PASS continuity steps=6 desktop_exit=true replay=0 memory_in_ipc=false stale=denied fresh=accepted model=fixture',
                  'PASS interrupted attempts=1 restart=true end=cancelled receipt=uncertain replay=0',
                  'attempts=1/2/1 conflicts=preserved budget=80/1024 model=fixture']
    elif case in ('sales','word'):
        word=case=='word'
        count=1 if word else 2
        cmd+=['scripts/check-sales.py','--word' if word else '--auto','--revise','--lose-reply','--bridge',paths['bridge']]
        expected=['SALES_INDEX recovery=true write_controls=0','SALES_RESUME read_only=true no_rewrite=true confirmed=true',
                  'SALES_INTERRUPTED picker=true writes=0','SALES_INTERRUPTED preview=true writes=0',
                  'SALES_MARKET sources=2 mismatch=visible evidence=exact unselected=absent',
                  'SALES_HISTORY versions=2 difference=verified local_only=true',
                  f'SALES_CHART native=true workbook_embedded={word} versions=2 values=matched',
                  f'SALES_REVISION_OFFICE original=unchanged files={count*2} versions=2 delta=-25.000001',
                  f'SALES_OFFICE real_files={count} sheets=4 word_tables=2 net=2225.000001 rate=22.50%']
        if not word:
            expected.append('SALES_PLAN local=1 read=1 handoff=1 unapproved=0')
        else:
            expected.append('SALES_UI verified mapping=2 rows=6 calls=0 returned=true')
    else:
        node=ROOT/'server/.local/v070/orange-personal-node'
        require(sha(node)==NODE,'Unverified 9B isolation fixture')
        host=os.environ.get('ORANGE_ADAPTER_TEST_HOST','')
        require(re.fullmatch(r'[a-z0-9_-]+@[A-Za-z0-9.-]+',host),'Configure the authorized Ubuntu 9B test host')
        socket=sp.check_output([ROOT/'server/.local/ubuntu-ssh','open'],cwd=ROOT,text=True,timeout=25).strip()
        if case=='network':
            lab=ROOT/'server/.local/g7-personal/controller9/network-coordinator'
            require(sha(lab)==COORDINATOR,'Unverified network lab')
            cmd+=['scripts/check-ubuntu-relay.py','--bridge',paths['bridge'],'--coordinator',lab,
                  '--simulate-wan',COORDINATOR,'--adaptive']
            expected=['NETWORK_ADAPTIVE selected=relay paired=true','NETWORK_COMPOSER stale=denied reservations=0 unchanged=true',
                      'NETWORK_BACKUP answer=true independent=true pending=false draft=false',
                      'NETWORK_WAN_RECOVERY original=true studio_turns=1','NETWORK_ADAPTIVE restored=relay original_binding=true',
                      'All tests passed!']
            with claim.open('x') as marker:
                json.dump(dict(bridge=sha(paths['bridge']),node=NODE,model=MODEL,coordinator=COORDINATOR),marker)
        elif case=='repair':
            cmd+=['scripts/check-ubuntu-queue.py','--source-repair','--orange-bridge',paths['bridge'],
                  '--orange-runner',paths['runner']]
            expected=['SOURCE_DEVICE confirmed=1 stale=denied duplicate=denied writes=0',
                      'SOURCE_DEVICE recovered=1 codex=false submissions=1 files=2 tests=3 replay=denied unapproved=denied rollback=true']
        else:
            cmd+=['scripts/check-studio-service.py','--digests','--bridge',paths['bridge'],'--daemon',paths['daemon']]
            expected=['DIGEST_APPROVED files=2 slots=2 seconds=60 stale=denied private=denied desktop=closed calls=0',
                      'DIGEST_TICK slot=1 confirmed=true model=9B isolated=true amount=checked',
                      'DIGEST_TICK slot=2 confirmed=true model=9B isolated=true amount=checked',
                      'DIGEST_DRIFT changed_after_approval=blocked reserved=0',
                      'DIGEST_RECOVERY instances=3 produced=2 reserved=512 replay=0 local_delete=true originals=retained',
                      'DAEMON digests=2 deleted=true revoked=true']
        cmd+=['--host',host,'--socket',socket,'--node',node,'--node-sha256',NODE]
        if case!='network':
            count=1 if case=='repair' else 2
            expected.append(f'GPU_QUEUE 9B=true tasks={count} slot=idle grant=released peers=unchanged scratch=removed')
            cmd+=['--claim',claim]
    env={k:v for k,v in os.environ.items() if not k.startswith(('ORANGE_', 'OA_', 'CODEX_'))}
    env.update(PUB_OFFLINE='true',CARGO_NET_OFFLINE='true',FLUTTER_SUPPRESS_ANALYTICS='true')
    if case in ('research','continuity'):
        env['ORANGE_GOAL_BRIDGE']=str(paths['bridge'])
    with log.open('x') as out:
        sp.run(cmd,cwd=cwd,check=True,env=env,stdout=out,stderr=sp.STDOUT)
    text=log.read_text()
    require(all(item in text for item in expected),'Missing verification markers')
    if case=='network':
        def event(label):
            row,=[line for line in text.splitlines() if line.startswith(label+' ')]
            return json.loads(row[len(label)+1:])
        lab=event('NETWORK_UBUNTU_LAB')
        device=event('NETWORK_UBUNTU_DESKTOP')
        require(lab['revoked'] and lab['permits']==0 and lab['interrupted']==1 and lab['coordinator']==COORDINATOR and
                device['marker_verified'] and device['originalPeersPreserved'] and device['paths']['adaptive_submit']==1 and
                device['gpu']=='released' and device['retained']==0 and device['node']==NODE,'Unexpected relay recovery')
        ms,=re.findall(r'NETWORK_WAN_RECOVERY original=true studio_turns=1 resume_ms=(\d+)',text)
        usage,=[row for row in text.splitlines() if row.startswith('NETWORK_USAGE ')]
        expected.append(usage)
        expected.append(f"simulated outage_ms={lab['outage_ms']} resume_ms={ms} submissions=1 revoked=true")
    elif case in ('repair','digests'):
        sent=json.loads(claim.read_bytes())
        name='runner' if case=='repair' else 'daemon'
        require(sent['bridge']==sha(paths['bridge']) and sent[name]==sha(paths[name]) and
                sent['model']==MODEL and sent['node']==NODE,'Claim and mounted binaries differ')
    return expected


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--receipt-sha256',required=True)
    parser.add_argument('--case',choices=('inspect','sales','word','research','continuity',*LIVE),required=True)
    parser.add_argument('--live-9b',action='store_true')
    args=parser.parse_args()
    require(__debug__ and sys.version_info[:2]==(3,12),'Requires assertions and Python 3.12')
    require(args.live_9b==(args.case in LIVE),'Only independent 9B trials require --live-9b')
    os.umask(0o077)
    meta,image=authorise(args.receipt_sha256)
    name='candidate-'+meta['commit'][:8]+'-'+args.case
    EVIDENCE.mkdir(parents=True,exist_ok=True)
    report=EVIDENCE/(name+'.json')
    claim=EVIDENCE/(name+'.claim')
    log=ROOT/'server/.local'/SERIES/(name+'.log')
    log.parent.mkdir(parents=True,exist_ok=True)
    require(all(not p.exists() and not p.is_symlink() for p in [report,claim,log]),
            'Prior result, log or one-use marker exists. Inspect it; do not replay.')
    with inspect(meta,image) as paths:
        info=dict(version=meta['version'],source=meta['commit'],image=meta['sha256'],
                  receipt=args.receipt_sha256,case=args.case,components={k:sha(v) for k,v in paths.items()},
                  codex=meta['engine']['sha256'],tools=meta['tools'])
        if args.case!='inspect':
            started=time.monotonic()
            info['verified']=verify_case(args.case,paths,claim,log)
            info['elapsed_ms']=round((time.monotonic()-started)*1000)
            info['log_sha256']=sha(log)
            if args.live_9b:
                info['claim_sha256']=sha(claim)
    require(meta['commit']==source() and sha(image)==meta['sha256'],'Source or image changed during verification')
    with report.open('x') as stream:
        json.dump(info,stream,sort_keys=True,indent=2)
        stream.write('\n')
    print('PASS',report.name,flush=True)


if __name__=='__main__':
    main()
