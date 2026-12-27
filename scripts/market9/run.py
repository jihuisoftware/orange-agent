"""One explicit 9B test purchase. Only ephemeral identities and private loopback listeners."""
from contextlib import contextmanager, ExitStack
from pathlib import Path
import hashlib
import json
import os
import re
import runpy
import secrets
import select
import shlex
import subprocess as sp
import sys
import tempfile
from urllib.parse import urlsplit
import uuid

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from build import BUILD, CACHE, MODEL, ROOT, TEST, VERSION, sha
SERVER = ROOT/'server'
sys.path.insert(0, str(SERVER/'scripts'))
from owned_postgres import database
from personal_gpu_trial import REMOTE
from personal_gpu_trial import LOADER

HOST = 'jh@192.168.0.9'
CLUSTER = runpy.run_path(str(SERVER/'scripts/check-index-clusters.py'))['Cluster']
DISCOVERY = runpy.run_path(str(SERVER/'scripts/check-personal-http-metrics.py'))['discovery']
BASE = ROOT/'services_plan/execution/evidence/v06-personal'
NAME = 'g7-market-9b-'+BUILD[:8]
PG = Path('/opt/homebrew/opt/postgresql@17/bin')


def worker_adapter(build):
    # Reuse all the existing readiness, mTLS, one-job, cleanup and journal
    # assertions. Both Linux executables now run in the same private directory.
    start = REMOTE.index("    print('ready',flush=True)")
    end = REMOTE.index('    config=work/',start)
    entry = """    where=Path(__file__).resolve().parent
    port,node_id,profile_id=sys.argv[1:]
    assert 1024<=int(port)<=65535
    args=dict(port=int(port),node=node_id,profile_id=profile_id,model=MODEL,
        handoff=False,recovery=False,waiter=False,contention=False)
    node=where/'orange-worker'
    pin(node,EXPECTED_WORKER)
    for name in ('ca.pem','client-aa.pem','client-aa.key'):
        (work/name).write_bytes((where/name).read_bytes())
"""
    entry = entry.replace('model=MODEL', 'model='+repr(MODEL)).replace('EXPECTED_WORKER',repr(build['worker']))
    text = REMOTE[:start]+entry+REMOTE[end:]
    # Pin the 9B profile independently of whatever the installed host serves.
    for old, new in [
        ("root/'qwen2.5-0.5b-instruct-q4_k_m.gguf'", "Path('/var/snap/ollama/common/models/blobs/sha256-"+MODEL+"')"),
        ('74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db',MODEL),
        ('minimum_free_mib=4096,maximum_model_mib=3072','minimum_free_mib=10500,maximum_model_mib=9476'),
        ("model_version='model-test'", "model_version="+repr(VERSION)),
        ("    initial=observe()", """    initial=observe()
    for name in list(os.environ):
        if name.startswith('ORANGE_'):del os.environ[name]"""),
        ("    print('released',flush=True)\n\nwork=", """    (where/'worker-released').touch(exist_ok=False)
    print('released',flush=True)

work="""),
    ]:
        assert text.count(old)==1,old
        text=text.replace(old,new)
    assert '0.5b' not in text and text.count(MODEL)==3
    compile(text,'personal_gpu_trial.py','exec')
    return text.encode()


def inputs():
    build=json.loads((CACHE/'build.json').read_bytes())
    assert build['source']==BUILD and build['model']==MODEL and build['test']==TEST
    assert sha(CACHE/'orange-worker')==build['worker'] and sha(CACHE/'worker_sessions')==build['harness']
    assert sha(CACHE/'inputs.json')==build['inputs'] and sha(HERE/'build.py')==build['tooling']
    sp.run(['git','diff','--quiet',BUILD,'--','core','services','server','network',
            'Cargo.toml','Cargo.lock','scripts/export_shared_workspace.py'],cwd=ROOT,check=True)
    files={'orange-worker':(CACHE/'orange-worker').read_bytes(),'worker_sessions':(CACHE/'worker_sessions').read_bytes(),
           'personal_gpu_trial.py':worker_adapter(build),'trial.py':(HERE/'trial.py').read_bytes()}
    for name, data in files.items():
        assert os.fsencode(Path.home()) not in data
    return build,files


def local_sql(cluster,name,statement):
    return cluster.sql(name,statement).strip()


@contextmanager
def pilot():
    # Cluster bootstrap rights never leave this computer. Both remote test
    # principals are disposable, non-superuser and have no role memberships.
    with tempfile.TemporaryDirectory(prefix='oa9-',dir='/private/tmp') as tmp:
        base=Path(tmp)
        cluster=CLUSTER(PG,base/'pg','pilot')
        try:
            cluster.start()
            with database(cluster.folder/'database-url','orange_trial_') as (name,_):
                login={}
                for principal in ['buyer','checker']:
                    pw=secrets.token_hex(24)
                    sp.run([PG/'psql','-Xwq','-v','ON_ERROR_STOP=1'],
                        env=dict(PATH=os.defpath,PGHOST='127.0.0.1',PGPORT=str(cluster.port),PGDATABASE=name,
                                 PGUSER=cluster.user,PGPASSWORD=cluster.password),
                        input=f"CREATE ROLE oa_{principal} LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION PASSWORD '{pw}';",
                        check=True,capture_output=True,text=True,timeout=9)
                    login[principal]=f'postgresql://oa_{principal}:{pw}@127.0.0.1:{cluster.port}/{name}'
                local_sql(cluster,name,f'ALTER DATABASE "{name}" OWNER TO oa_buyer')
                local_sql(cluster,name,'ALTER DEFAULT PRIVILEGES FOR ROLE oa_buyer IN SCHEMA public GRANT SELECT,INSERT,UPDATE ON TABLES TO oa_checker')
                url=base/'test-connection'
                url.write_text(login['buyer'])
                yield cluster,name,url,login
        finally:
            cluster.stop()


def trial_operation(cluster,name,url,event):
    action=event['op']
    if action=='start':
        assert event['ids']==[]
        args=['start','--sandbox-funds']
    else:
        assert action=='list-node'
        # Only the sole new, local dev board with the pinned model can be
        # listed. No operator command, URL, quota or price is set by the peer.
        query="""SELECT concat_ws(',', n.owner_id,n.node_id,p.price_version)
            FROM nodes n JOIN text_prices p USING(node_id)
            JOIN reviewed_gpu_profiles g ON g.node_id=p.node_id AND g.execution_profile_id=p.execution_profile_id
            WHERE n.environment='dev' AND g.profile->>'model_sha256'='%s'""" % MODEL
        ids=local_sql(cluster,name,query).split(',')
        assert len(ids)==3 and all(str(uuid.UUID(x,version=4))==x for x in ids)
        assert event['ids']==ids
        args=['list-node','--provider',ids[0],'--node',ids[1],'--price-version',ids[2],
              '--max-jobs','1','--max-credits','1000','--hours','1']
    result=sp.run([sys.executable,'-IB',SERVER/'distribution/personal/trial.py','--database-url-file',url,*args],
                  env=dict(PATH=str(PG)+':'+os.defpath),cwd=url.parent,capture_output=True,timeout=25)
    if result.returncode:raise RuntimeError('Local pilot authorization failed for '+action)
    return json.loads(result.stdout)


def connection():
    master=sp.check_output([SERVER/'.local/ubuntu-ssh','open'],text=True,timeout=30).strip()
    ssh=['/usr/bin/ssh','-F','/dev/null','-T','-S',master,'-oForwardAgent=no',
         '-oBatchMode=yes','-oStrictHostKeyChecking=yes','-oProxyCommand=false']
    sp.run(ssh+['-O','check',HOST],check=True,timeout=8)
    return ssh


@contextmanager
def forward(ssh,port):
    assert 1024<=port<=65535
    route=['-R', f'127.0.0.1:{port}:127.0.0.1:{port}', HOST]
    sp.run(ssh+['-O','forward',*route],check=True,timeout=8)
    try: yield
    finally: sp.run(ssh+['-O','cancel',*route],check=True,timeout=8)


def line(remote,seconds=60):
    if not select.select([remote.stdout],[],[],seconds)[0]:
        raise TimeoutError('Fixture observation timed out')
    msg=remote.stdout.readline(4096)
    if not msg or not msg.endswith(b'\n'):raise RuntimeError('Incomplete Linux fixture response')
    return msg.strip()


def send(remote,value):
    remote.stdin.write(json.dumps(value).encode()+b'\n')
    remote.stdin.flush()


def verify(data):
    ledger,device = data['events']
    m=re.fullmatch(r'USD_MICROS initial=10000000 charge=(\d+) fee=(\d+) pending=(\d+) available=(\d+) '
                   r'held=0 result=read cross_owner=denied refund_cents=(\d+) audit=(\{.*\})',ledger)
    assert m and data['temporary_removed'] and data['device_idle'] and data['peers_unchanged']
    charge,fee,pending,available,refund=map(int,m.groups()[:5])
    assert 0<charge<=990 and fee==charge//20 and pending==charge-fee
    assert available==10000000-charge and refund==available//10000
    audit=json.loads(m[6])
    assert audit==dict(batch='trial',unit='usd-micro-v1',market_fee_bps=500,issued=1,activated=1,
             redeemed=1,void=0,channel_cost='590000',gift_credited='0',purchased_credited='10000000',
             spent=str(charge),refunded=str(refund*10000),job_held='0',refund_held='0',
             available=str(available%10000),mismatches=0)
    gpu=re.fullmatch(r'PERSONAL_GPU orders=1 attempts=1 charge=(\d+) verified=true cpu_receipts=0 '
                     r'gpu_receipts=1 before=(\d+) lowest=(\d+) after=(\d+) remaining=0',device)
    assert gpu
    bill,before,low,after=map(int,gpu.groups())
    assert bill==charge and low>=1024 and 128<before-low<=9476 and before>=10500 and after>=10500 and after+64>=before
    return dict(micros=charge,fee=fee,provider_pending=pending,refunded=refund*10000,remainder=available%10000,
                gpu_mib=dict(before=before,low=low,after=after))


def run():
    if not __debug__:raise ValueError('Requires assertions')
    os.umask(0o077)
    target=BASE/(NAME+'.json')
    claim=target.with_suffix('.claim')
    if target.exists():
        saved=json.loads(target.read_bytes())
        assert saved['summary']==verify(saved['receipt']) and saved['model']==MODEL and saved['source']==BUILD
        print('Verified existing evidence, no new submission.',saved['summary'])
        return
    assert sys.argv[1:]==['--live-9b'] and not claim.exists()
    build,files=inputs()
    header={k:[hashlib.sha256(v).hexdigest(),len(v)] for k,v in files.items()}
    ssh=connection()
    script=(HERE/'ubuntu.py').read_bytes()
    launcher=shlex.join(['python3','-IBu','-c',LOADER,str(len(script)),hashlib.sha256(script).hexdigest()])
    with sp.Popen([*ssh,HOST,launcher],stdin=sp.PIPE,stdout=sp.PIPE,bufsize=0) as remote:
        try:
            remote.stdin.write(script)
            assert line(remote)==b'ready'
            send(remote,header)
            for value in files.values():
                view=memoryview(value)
                while view:
                    done=remote.stdin.write(view[:65536])
                    assert done
                    view=view[done:]
            remote.stdin.flush()
            assert line(remote,110)==b'fixture-ready'
            print('9B model and Linux binaries verified. No dispatch yet.',flush=True)
            with ExitStack() as stack:
                cluster,name,url,accounts=stack.enter_context(pilot())
                issuer=stack.enter_context(DISCOVERY())
                for port in (cluster.port,urlsplit(issuer).port):
                    stack.enter_context(forward(ssh,port))
                with claim.open('x') as f:
                    json.dump(dict(source=BUILD,worker=build['worker'],test=TEST,model=MODEL),f)
                    f.flush()
                    os.fsync(f.fileno())
                send(remote,dict(accounts,trial=name,issuer=issuer))
                try:
                    for op in ('start','list-node'):
                        event=json.loads(line(remote,155))
                        if event.get('op')=='failed':
                            print('Failure before',op,event,flush=True)
                        assert event['op']==op
                        send(remote,dict(op=op,result=trial_operation(cluster,name,url,event)))
                        print('Temporary USD sandbox',op,flush=True)
                    answer=json.loads(line(remote,235))
                    if answer.get('op')=='failed':
                        print('Failure in order',answer,flush=True)
                    assert answer['op']=='done'
                    summary=verify(answer)
                    assert remote.wait(timeout=15)==0
                finally:
                    remote.stdin.close()
                    if remote.poll() is None:remote.wait(timeout=110)
                    if local_sql(cluster,name,"SELECT to_regclass('public.personal_trial_holds') IS NOT NULL")=='t':
                        count=local_sql(cluster,name,"SELECT count(*) FROM personal_trial_holds")
                        print('Personal orders in scratch DB:',count,flush=True)
                        if remote.returncode==0:
                            assert count=='1'
        finally:
            if not remote.stdin.closed:remote.stdin.close()
            if remote.poll() is None:remote.wait(timeout=120)
    result=dict(build,receipt=answer,summary=summary,profiles=header,ubuntu=sha(HERE/'ubuntu.py'),launcher=sha(Path(__file__)),
        scope='Isolated personal pilot, real PostgreSQL and Linux mTLS GPU worker, Ubuntu CPU meter, synthetic identities, card and refund. No external payment.',
        cleanup='Cluster stopped, database removed, ports closed, scratch removed.')
    with target.open('x') as f:json.dump(result,f,indent=2);f.write('\n')
    print('PASS',summary)


if __name__=='__main__':run()
