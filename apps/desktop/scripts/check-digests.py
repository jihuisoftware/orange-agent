"""Exercise the desktop and private daemon on synthetic documents only."""
from pathlib import Path
import json
import os
import subprocess as sp
import tempfile
import time

from daemon_recovery import local_service, send
from environment import ROOT, APP, tool_environment

BINARY=ROOT/'target/debug/orange-agentd'


def files(profile,call):
    assert call('prepare_digest_inbox')==dict(files=[],skipped=0)
    inbox=profile/'inbox'
    assert inbox.is_dir() and not inbox.is_symlink() and inbox.stat().st_mode&0o077==0
    for file,text in [('a.md','Order code CITRUS842. All 12 crates were delivered.'),
                      ('b.txt','Order code GREEN613. The 25 crates are awaiting pickup.'),
                      ('drift.txt','NONSCHEDULED draft'),('.hidden.txt','hidden'),
                      ('private.txt','[local-only] private')]:
        (inbox/file).write_text(text)
    (inbox/'nested').mkdir()
    (inbox/'nested/nested.txt').write_text('nested')
    (inbox/'link.txt').symlink_to('a.md')
    result=call('digest_files')
    assert [f['name'] for f in result['files']]==['a.md','b.txt','drift.txt','private.txt'] and result['skipped']==1
    return inbox


def screen(env,tools,mode):
    result=sp.run([tools['flutter'],'--no-version-check','--suppress-analytics','test','--no-pub','--reporter',
                   'expanded','acceptance/digest_service_test.dart'],cwd=APP,env=dict(env,ORANGE_DIGEST_CASE=mode),
                  capture_output=True,text=True,timeout=160)
    expected='DIGEST_UI '+mode
    if result.returncode or expected not in result.stdout or 'All tests passed!' not in result.stdout:
        for line in (result.stdout+'\n'+result.stderr).splitlines():
            if mode=='offline' or any(mark in line for mark in ['DIGEST_WAIT','digest_service_test.dart:','Error:','EXCEPTION','TestFailure']):
                print(line[:180])
        raise RuntimeError('Digest screen failed '+mode)
    print(next(row for row in result.stdout.splitlines() if expected in row),flush=True)


def offline():
    if not __debug__:raise RuntimeError('assertions required')
    os.umask(0o077)
    env,tools=tool_environment()
    with tempfile.TemporaryDirectory(prefix='oa-goal-',dir='/private/tmp') as temp:
        profile=Path(temp)/'client'
        profile.mkdir(mode=0o700)
        env.update(ORANGE_OWNED_FIXTURE=temp,ORANGE_OWNED_BRIDGE=str(ROOT/'target/debug/liborange_desktop_bridge.dylib'))
        with local_service(BINARY,profile) as (first,call):
            files(profile,call)
            screen(env,tools,'offline')
            assert call('digests')==[] and call('status')['jobs']==[]
        with local_service(BINARY,profile) as (second,call):
            assert second!=first and call('digests')==[]
            send(BINARY,profile,first,'digest_files',expected='STALE_INSTANCE')
            assert len(call('digest_files')['files'])==4
    print('DIGEST_LOCAL scope=private drawer=no-model symlink=blocked stale=denied tasks=0')


def verify_live(root,env,tools,inputs,claim,ui,binary=BINARY):
    """Two distinct, approved inputs. No client is running when either is due."""
    profile=root/'client'
    ui(root,env,tools,'pair')
    with local_service(binary,profile) as (first,call):
        call('suspend')
        inbox=files(profile,call)
        choice,=[t for t in call('models',include_owned=True) if inputs['model'] in t['name'] and t['available']]
        target=choice['target']
        (root/'target').write_text(target)
        def sample(filename):
            return dict(target=target,mode='bundle',files=[filename],times=[int(time.time())+30],
                        limit=128,instruction='Summarize this file.')
        call('preview_digest',schedule=sample('private.txt'),expected='TEXT_LOCAL_ONLY')
        call('preview_digest',schedule=dict(sample('a.md'),mode='changes'),expected='DIGEST_CALENDAR')
        drift=inbox/'drift.txt'
        offer=call('preview_digest',schedule=sample('drift.txt'))
        drift.write_text('NONSCHEDULED unreviewed')
        call('approve_digest',ticket=offer['ticket'],expected='DIGEST_CHANGED')
        call('approve_digest',ticket=offer['ticket'],expected='APPROVAL_INVALID')
        assert not call('digests') and not call('status')['jobs']
        with claim.open('x') as f:
            json.dump(inputs,f)
            f.flush()
            os.fsync(f.fileno())
        screen(env,tools,'submit')
        item,=call('digests')
        assert item['phase']=='active' and item['budget']==512 and item['reserved']==0 and not item['occurrences']
        assert item['schedule']['files']==['a.md','b.txt'] and item['schedule']['target']==target
        assert item['schedule']['mode']=='series' and not call('status')['jobs']
        times=item['schedule']['times']
        assert len(times)==2 and times[0]>time.time()+8 and times[1]-times[0]==60
        call('control_digest',id=item['id'],revision=item['revision'],action='pause')
        call('control_digest',id=item['id'],revision=item['revision'],action='resume',expected='STUDIO_CHANGED')
        paused,=call('digests')
        assert paused['phase']=='paused'
        call('control_digest',id=paused['id'],revision=paused['revision'],action='resume')
        # A second plan has a different file and must stop at dispatch.
        changed=call('preview_digest',schedule=sample('drift.txt'))
        call('approve_digest',ticket=changed['ticket'])
        call('approve_digest',ticket=changed['ticket'],expected='APPROVAL_INVALID')
        drift.write_text('NONSCHEDULED not approved')
        assert not call('status')['jobs']
        print('DIGEST_APPROVED files=2 slots=2 seconds=60 stale=denied private=denied desktop=closed calls=0',flush=True)
    def record(call,id):
        return next(plan for plan in call('digests') if plan['id']==id)
    def wait(call,n):
        time.sleep(max(0,times[n-1]+6-time.time()))
        deadline=time.monotonic()+58
        while True:
            row=record(call,item['id'])
            assert len(row['occurrences'])<=n, 'unexpected extra dispatch'
            if len(row['occurrences'])==n:
                entry=row['occurrences'][0]
                if entry['phase']=='done':break
                if entry['phase'] not in ('running','queued'):
                    raise RuntimeError('Check original digest receipt: '+entry['phase']+' '+str(entry['issue']))
            if time.monotonic()>=deadline:
                raise TimeoutError('Missing original receipt. Do not resubmit.')
            time.sleep(0.6)
        assert entry['slot']==n-1 and entry['due']==times[n-1] and entry['recorded']>=entry['due']
        assert row['reserved']==n*256 and len(call('status')['jobs'])==n
        value=call('answer',job=entry['job'])['answer']
        assert ('CITRUS842' if n==1 else 'GREEN613') in value
        assert ('12' if n==1 else '25') in value
        assert ('GREEN613' if n==1 else 'CITRUS842') not in value
        print(f'DIGEST_TICK slot={n} confirmed=true model=9B isolated=true amount=checked',flush=True)
        return entry['job']
    with local_service(binary,profile) as (second,call):
        assert first!=second
        send(binary,profile,first,'approve_digest',ticket=changed['ticket'],expected='STALE_INSTANCE')
        if call('status')['suspended']:call('resume')
        first_job=wait(call,1)
        stopped=record(call,changed['id'])
        assert stopped['phase']=='review' and stopped['issue']=='DIGEST_CHANGED' and not stopped['occurrences']
        call('control_digest',id=stopped['id'],revision=stopped['revision'],action='revoke')
        print('DIGEST_DRIFT changed_after_approval=blocked reserved=0',flush=True)
    with local_service(binary,profile) as (third,call):
        assert third not in (first,second)
        if call('status')['suspended']:call('resume')
        assert record(call,item['id'])['occurrences'][0]['job']==first_job
        last=wait(call,2)
        assert last!=first_job
        deadline=time.monotonic()+18
        while record(call,item['id'])['phase']!='completed':
            if time.monotonic()>deadline:raise TimeoutError('final calendar state not committed')
            time.sleep(.5)
        done=record(call,item['id'])
        assert [r['job'] for r in done['occurrences']]==[last,first_job]
        assert len({r['source'] for r in done['occurrences']})==2
        (root/'runs.json').write_text(json.dumps(done))
        # Always perform terminal cleanup and collect the release proof, even
        # when the final Flutter surface fails to display committed receipts.
        failure=None
        try:
            screen(env,tools,'reopen')
        except (RuntimeError,sp.TimeoutExpired) as exc:
            failure=exc
        assert len(call('status')['jobs'])==2
        for row in call('digests'):
            call('control_digest',id=row['id'],revision=row['revision'],action='delete')
        assert not call('digests') and not call('status')['jobs']
        assert 'CITRUS842' in (inbox/'a.md').read_text() and 'GREEN613' in (inbox/'b.txt').read_text()
        print('DIGEST_RECOVERY instances=3 produced=2 reserved=512 replay=0 local_delete=true originals=retained',flush=True)
    ui(root,env,tools,'digest-cleanup')
    return failure


if __name__=='__main__':offline()
