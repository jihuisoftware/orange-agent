"""Run one friend order from a signed desktop bridge through the native Linux User API."""
import hashlib
import json
import os
from pathlib import Path
import re
import runpy
import secrets
import shlex
import signal
import socket
import subprocess as sp
import sys
import tempfile
import time
import uuid
from contextlib import contextmanager, ExitStack
from urllib.parse import urlsplit

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from paired_build import PAIR, RELEASE, verified_sources
from build import BUILD, CACHE, MODEL, VERSION, SIZE, ROOT, sha
from run import BASE, HOST, LOADER, DISCOVERY, SERVER, connection, forward, line, pilot, send, worker_adapter

sys.path.insert(0,str(SERVER/'scripts'))
from verified_platform_archive import unpack_archive

DESK=ROOT/'apps/desktop'
DRIVER=DESK/'apps/desktop/acceptance/personal_voucher_order_test.dart'
PAIRING=runpy.run_path(str(SERVER/'scripts/check-personal-pairing.py'))
REC=BASE/'g7-128-friend-order.json'
CLAIM=REC.with_suffix('.claim')
IMAGE='c3a42586bda1c47acd668023b71cb485063e8ad927a4acea598f6cc51debfeac'
BRIDGE='9d2d2deaa19b3f9f976776911e89b214bc1aaeeb3a597ef163f5565df5659cf2'


def read(path):
    return json.loads(path.read_bytes())


def fixed_inputs():
    verified_sources()
    built=read(PAIR/'build.json')
    worker=read(CACHE/'build.json')
    prior=read(BASE/('g7-market-9b-'+BUILD[:8]+'.json'))
    assert built['desktop']==RELEASE and built['source']==worker['source']==BUILD
    assert built['builder']==sha(HERE/'paired_build.py') and built['inspector']==sha(HERE/'meter_receipt.rs')
    assert sha(CACHE/'orange-worker')==worker['worker']==prior['worker']
    assert sha(PAIR/'orange-user-api')==built['api'] and sha(PAIR/'meter_receipt')==built['meter']
    assert sha(HERE/'ubuntu.py')==prior['ubuntu']
    assert sha(HERE/'run.py')==prior['launcher']
    assert not sp.call(['git','diff','--quiet',RELEASE,'--',DRIVER],cwd=ROOT)
    adapter=worker_adapter(worker)
    assert [hashlib.sha256(adapter).hexdigest(),len(adapter)]==prior['profiles']['personal_gpu_trial.py']
    return {'orange-user-api':(PAIR/'orange-user-api').read_bytes(), 'meter_receipt':(PAIR/'meter_receipt').read_bytes(),
            'orange-worker':(CACHE/'orange-worker').read_bytes(), 'worker.py':adapter,
            'ubuntu.py':(HERE/'ubuntu.py').read_bytes()}


@contextmanager
def kit():
    previous=read(BASE/'g7-128-delivery.json')
    assert previous['commit']==RELEASE and previous['shared']==BUILD
    image=ROOT/previous['desktop']
    assert sha(image)==IMAGE and sha(image.with_suffix('.json'))==previous['release_manifest']
    release=read(image.with_suffix('.json'))
    archive=release['platform']
    assert archive['revision']==BUILD
    with tempfile.TemporaryDirectory(dir='/private/tmp',prefix='oa9-kit-') as tmp:
        root=Path(tmp)
        sp.run(['hdiutil','attach','-quiet','-readonly','-nobrowse','-noautoopen','-mountpoint',root,image],check=True,timeout=95)
        try:
            app=root/'Orange Agent.app'
            bridge=app/'Contents/Frameworks/orange_desktop_bridge.framework/Versions/A/orange_desktop_bridge'
            assert sha(bridge)==BRIDGE
            sp.run(['codesign','--verify','--strict','--deep',app],check=True,timeout=95)
            with unpack_archive(root/'Orange-Platform'/archive['archive'],archive['sha256']) as unpacked:
                assert sha(unpacked/'bin/orange-user-api')==archive['binaries']['orange-user-api']
                yield bridge,unpacked
        finally:
            sp.run(['hdiutil','detach',root],check=True,timeout=105)


def uid():
    return str(uuid.uuid4())


def checked_uuid(value):
    assert str(uuid.UUID(value,version=4))==value
    return value


def digest(value):
    assert re.fullmatch('[a-f0-9]{64}',value)
    return value


def json_literal(data):
    return "convert_from(decode('"+json.dumps(data).encode().hex()+"','hex'),'utf8')::jsonb"


@contextmanager
def route(ssh, api):
    assert isinstance(api,int) and 1024<=api<=65535
    with socket.socket() as sock:
        sock.bind(('127.0.0.1',0))
        local=sock.getsockname()[1]
    mapping=['-L',f'127.0.0.1:{local}:127.0.0.1:{api}',HOST]
    sp.run([*ssh,'-O','forward',*mapping],check=True,timeout=10)
    try:yield local
    finally:sp.run([*ssh,'-O','cancel',*mapping],check=True,timeout=10)


def authorize_sandbox(sql, review, ids):
    buyer,user,provider,seller,node,profile,price=ids
    meter,gpu=review['meter'],review['review']
    assert gpu['node_id']==node and gpu['execution_profile_id']==profile
    spec=gpu['profile']
    for part in (meter,spec):
        assert part['model_version']==VERSION and part['model_sha256']==MODEL and part['context_tokens']==4096
    assert spec['model_bytes']==SIZE and spec['startup_timeout_ms']==120000
    assert spec['executable_sha256']=='cb1334e238035bdd5976066b9298296f3ddccbc771885fd96b8c7083a2452b47'
    assert meter['executable_sha256']==hashlib.sha256(runpy.run_path(str(HERE/'ubuntu.py'))['METER']).hexdigest()
    policy=spec['policy']
    board=policy['uuid']
    assert re.fullmatch(r'GPU-[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}',board)
    assert policy==dict(uuid=board,minimum_free_mib=10500,maximum_model_mib=9476,reserve_mib=1024)
    engine=digest(gpu['execution_profile_digest'])
    meter_id=digest(meter['profile_digest'])
    assert engine!=digest(meter['execution_digest'])
    caps=digest(gpu['capabilities_digest'])
    leaf=digest(review['leaf'])
    sql(f"""BEGIN;
        INSERT INTO owners(owner_id) VALUES ('{buyer}'),('{provider}');
        INSERT INTO wallets(owner_id) VALUES ('{buyer}'),('{provider}');
        INSERT INTO users(user_id,issuer,subject,personal_owner_id) VALUES
        ('{user}','paired-fixture','{user}','{buyer}'),('{seller}','paired-fixture','{seller}','{provider}');
        INSERT INTO nodes(node_id,owner_id,environment,region_id,state) VALUES('{node}','{provider}','dev','jp','offline');
        INSERT INTO worker_credentials(certificate_sha256,node_id,enrollment_user_id,not_before,expires_at)
            VALUES('{leaf}','{node}','{seller}',now()-interval '1 minute',now()+interval '20 minutes');
        INSERT INTO model_legacy_profile_pins(execution_profile_id,model_version_id,model_sha256,execution_profile_digest)
            VALUES('{profile}','{VERSION}','{MODEL}','{engine}');
        INSERT INTO reviewed_execution_profiles(execution_profile_id,model_version_id,model_sha256,execution_profile_digest)
            VALUES('{profile}','{VERSION}','{MODEL}','{engine}');
        INSERT INTO trusted_meter_profiles(profile_digest,descriptor) VALUES('{meter_id}',{json_literal(meter)});
        INSERT INTO personal_gpu_boards(node_id,owner_id,board) VALUES('{node}','{provider}','{board}');
        INSERT INTO reviewed_gpu_profiles(execution_profile_id,node_id,profile,meter_profile_digest,capabilities_digest,context_tokens)
            VALUES('{profile}','{node}',{json_literal(spec)},'{meter_id}','{caps}',4096);
        INSERT INTO text_prices(price_version,node_id,execution_profile_id,meter_profile_digest,input_price,output_price,output_limit)
            VALUES('{price}','{node}','{profile}','{meter_id}',2000,6000,128);
        COMMIT;""")
    assert sql(f"""SELECT purchased=0 AND earned=0 AND gift=0
        AND NOT EXISTS(SELECT FROM nodes WHERE owner_id='{buyer}')
        AND NOT EXISTS(SELECT FROM budget_roots WHERE owner_id='{buyer}')
        AND NOT EXISTS(SELECT FROM jobs) FROM wallets WHERE owner_id='{buyer}'""")=='t'
    return meter_id


def settle(sql, ids, ref, voucher, job, invocation):
    buyer,user,provider,seller,node,profile,price=ids
    assert sql("SELECT count(*) FROM jobs")=='1'
    assert sql("SELECT count(*) FROM worker_execution_attempts")=='1'
    proof=sql(f"""SELECT json_build_object('charge', r.charge,'fee',r.platform_fee,'pending',r.provider_pending,
                'input',r.input_units,'output',r.output_units,'reserved',r.reserved,'recovery',g.evidence->'recovery')
        FROM personal_trial_receipts r JOIN jobs j USING(job_id)
        JOIN personal_trial_holds h USING(job_id)
        JOIN test_job_lot_allocations a USING(job_id)
        JOIN test_purchase_lots l ON l.order_id=a.order_id AND l.owner_id=r.buyer
        JOIN wallets w ON w.owner_id=r.buyer JOIN wallets v ON v.owner_id=r.provider
        JOIN worker_gpu_cleanup_receipts g ON g.job_id=r.job_id
        JOIN budget_roots b ON b.owner_id=r.buyer AND b.root_budget_id=j.root_budget_id
        WHERE r.job_id='{job}' AND r.verified AND j.execution_state='succeeded' AND j.settlement_state='settled'
        AND j.invocation_id='{invocation}' AND r.buyer='{buyer}' AND r.provider='{provider}' AND r.price_version='{price}'
        AND h.invite_id='{ref}' AND a.order_id='voucher:{voucher}' AND r.charge=a.charged
        AND l.spent=r.charge AND l.available=10000000-r.charge AND w.purchased=l.available
        AND l.job_held=0 AND w.reserved_purchased=0 AND v.pending_earned=r.provider_pending
        AND b.spent=r.charge AND b.reserved=0 AND r.input_price=2000 AND r.output_price=6000
        AND g.evidence->'profile'->>'model_sha256'='{MODEL}'
        AND NOT EXISTS(SELECT FROM worker_cpu_cleanup_receipts WHERE job_id=r.job_id)
        AND NOT EXISTS(SELECT FROM personal_selected_slots WHERE job_id=r.job_id)""")
    assert proof and '\n' not in proof
    metrics=json.loads(proof)
    gpu=metrics.pop('recovery')
    assert gpu['remaining_processes']==0
    metrics['memory_mib']=[gpu[k] for k in ('before_mib','lowest_free_mib','after_mib')]
    check_bill(metrics)
    return metrics


def check_bill(bill):
    assert 1<=bill['output']<=32 and bill['input']>0
    assert bill['charge']==bill['input']*2+bill['output']*6
    assert 0<bill['charge']<=bill['reserved']<=990
    assert bill['fee']==bill['charge']//20 and bill['pending']==bill['charge']-bill['fee']>0
    start,low,end=bill['memory_mib']
    assert min(start,end)>=10500 and 128<start-low<=9476 and low>=1024 and end+64>=start


def write_file(folder,name,text=''):
    stage=folder/(name+'.staging')
    with stage.open('x') as stream:
        stream.write(text)
    assert not (folder/name).exists()
    stage.rename(folder/name)


@contextmanager
def client(folder,port,bridge):
    # Same signed native bridge as the DMG. Only the login ceremony is
    # substituted; all wallet, budget and order operations go over HTTPS.
    cmd=[sys.executable,'-B',SERVER/'scripts/review_desktop.py',folder,str(port),DESK,bridge,'voucher']
    env={k:v for k,v in os.environ.items() if not k.startswith(('STRIPE_','ORANGE_','CODEX_'))}
    with (folder/'client.log').open('xb') as logfile,sp.Popen(cmd,cwd=ROOT,env=env,stdout=logfile,
            stderr=sp.STDOUT,start_new_session=True) as child:
        def wait(name):
            deadline=time.monotonic()+205
            path=folder/name
            while not path.exists():
                if child.poll() is not None or time.monotonic()>deadline:
                    raise RuntimeError('Desktop stopped before '+name)
                time.sleep(.08)
            assert path.is_file() and not path.is_symlink() and path.stat().st_size<4096
            return path
        try:
            yield wait
            assert child.wait(timeout=40)==0
        finally:
            if child.poll() is None:
                os.killpg(child.pid,signal.SIGTERM)
                child.wait(timeout=20)
            if child.returncode:
                text=(folder/'client.log').read_text(errors='replace')
                for value in re.findall(r'\b(?:ORDER|CHECKOUT|ACCOUNT|RESULT|WALLET)_[A-Z_]+\b',text)[:3]:
                    print('Client error:',value)
                for location in re.findall(r'personal_voucher_order_test.dart:\d+:\d+',text)[:2]:
                    print('Assertion:',location)
    assert 'All tests passed!' in (folder/'client.log').read_text()


def authorize_client(sql,folder,wait,ids,role,scope):
    owner,user=ids[:2]
    challenge=read(wait(role+'.json'))
    assert set(challenge)=={'grant','verifier'}
    grant=checked_uuid(challenge['grant'])
    verifier=digest(challenge['verifier'])
    proof=secrets.token_hex(16)
    session=uid()
    sql(f"""BEGIN;
        INSERT INTO user_sessions(token_hash,session_id,user_id,csrf_token,auth_time,idle_expires_at,absolute_expires_at)
          SELECT '{secrets.token_hex(32)}','{session}','{user}','{secrets.token_hex(24)}',t,t+600,t+900
          FROM (SELECT extract(epoch FROM clock_timestamp())::bigint t)x;
        INSERT INTO personal_job_pairings(pairing_id,session_id,user_id,owner_id,verifier,expires_unix,accepted,desktop_scope,proof_hash)
          VALUES ('{grant}','{session}','{user}','{owner}','{verifier}',extract(epoch FROM clock_timestamp())::bigint+180,false,
          '{scope}','{PAIRING["digest"](proof)}');
        COMMIT;""")
    write_file(folder,role+'.proof',proof)


def exercise(remote,ssh,unpacked,bridge,db,cluster,name,url,issuer):
    buyer,user,provider,seller,node,profile,price=ids=[uid() for _ in range(7)]
    sql=PAIRING['database_client'](db['buyer'])
    assert sql("SELECT current_database()")==name and name.startswith('orange_trial_')
    def voucher(*args,checker=False):
        result=sp.run([unpacked/'bin/orange-user-api','--usd-sandbox',*args],cwd=url.parent,
            env=dict(PATH=os.defpath,ORANGE_ENV='development',DATABASE_URL=db['checker' if checker else 'buyer']),
            text=True,capture_output=True,timeout=50)
        if result.returncode:
            raise RuntimeError('Test voucher operation failed: '+args[0])
        return json.loads(result.stdout)
    def operator(*args):
        result=sp.run([sys.executable,'-IB',unpacked/'trial.py','--database-url-file',url,*args],
                      cwd=url.parent,capture_output=True,timeout=25)
        if result.returncode:raise RuntimeError('Local sandbox operation failed: '+args[0])
        return json.loads(result.stdout)
    assert voucher('init')['fee_bps']==500
    send(remote,dict(db=db['buyer'],issuer=issuer,node=node,profile=profile))
    review=json.loads(line(remote,265))
    meter=authorize_sandbox(sql,review,ids)
    print('Verified native API and 9B meter; buyer has no nodes, orders, budgets or funds.', flush=True)
    operator('start','--sandbox-funds')
    ref=operator('invite','--buyer',buyer,'--node',node,'--hours','1',
                 '--max-jobs','1','--max-credits','990','--price-version',price)
    assert ref['provider']==provider and ref['buyer']==buyer
    invitation=checked_uuid(ref['invite_id'])
    with route(ssh,review['api']) as port, tempfile.TemporaryDirectory(dir='/private/tmp',prefix='oa-dialogue-') as tmp:
        folder=Path(tmp)
        with client(folder,port,bridge) as wait:
            # The client cannot reach the submit call without verified-credit.
            wait('checkout.json')
            card=voucher('issue','purchased','10','paired128')
            voucher_id=checked_uuid(card['voucher_id'])
            voucher('activate',voucher_id,voucher_id,'590000')
            write_file(folder,'test-card',card['code'])
            authorize_client(sql,folder,wait,ids,'checkout','checkout:test')
            wait('order.json')
            assert sql(f"""SELECT purchased=10000000 AND reserved_purchased=0
                    AND (SELECT count(*) FROM test_purchase_lots WHERE owner_id='{buyer}')=1
                    AND NOT EXISTS(SELECT FROM jobs) FROM wallets WHERE owner_id='{buyer}'""")=='t'
            authorize_client(sql,folder,wait,ids,'order','text:order')
            remote.stdin.write(b'allow-one\n')
            remote.stdin.flush()
            assert line(remote,50)==b'armed'
            deadline=time.monotonic()+34
            while sql(f"SELECT personal_gpu_live('{node}','{profile}','{meter}') AND personal_gate_allows('{node}',clock_timestamp())")!='t':
                if time.monotonic()>deadline:raise RuntimeError('No fresh mTLS GPU heartbeat')
                time.sleep(.2)
            print('One card credit and one private offer. Starting desktop order.',flush=True)
            with CLAIM.open('x') as receipt:
                json.dump(dict(image=IMAGE,source=BUILD,model=MODEL,attempt_limit=1),receipt)
                receipt.flush()
                os.fsync(receipt.fileno())
            write_file(folder,'verified-credit')
            link=read(wait('submitted.json'))
            job,invocation=link['job'],checked_uuid(link['invocation'])
            assert re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}',job)
            assert line(remote,185)==b'released'
            bill=settle(sql,ids,invitation,voucher_id,job,invocation)
            refund=str((10000000-bill['charge'])//10000)
            request=uid()
            assert voucher('hold',voucher_id,request,refund)['state']=='held'
            assert voucher('finish',voucher_id,request,refund,'succeeded','paired128',checker=True)['state']=='succeeded'
            report=voucher('report','paired128')
            assert report['spent']==str(bill['charge']) and report['refunded']==str(int(refund)*10000)
            assert report['job_held']==report['refund_held']=='0' and report['mismatches']==0
            write_file(folder,'settled')
            authorize_client(sql,folder,wait,ids,'result','text:result')
            authorize_client(sql,folder,wait,ids,'history','wallet:activity')
            wait('verified-wallet')
        assert card['code'] not in (folder/'client.log').read_text()
        assert sql(f"""SELECT count(*)=4 AND bool_and(revoked) AND count(DISTINCT desktop_scope)=4
                       FROM personal_job_grants WHERE owner_id='{buyer}'""")=='t'
        assert sql("SELECT count(*) FROM personal_listings")=='0'
    remote.stdin.write(b'close\n')
    remote.stdin.flush()
    assert line(remote,95)==b'clean' and remote.wait(timeout=15)==0
    return dict(ledger=report,bill=bill,closed_grants=4,orders=1,attempts=1,cpu_receipts=0,
                source_scope='friend_grant',buyer_initial=0,public_listings=0,read_back=True,
                funding='purchased',meter_profile=meter,temporary_removed=True)


def transmit(remote,script,files):
    def put(data):
        view=memoryview(data)
        while view:
            written=remote.stdin.write(view[:65536])
            assert written
            view=view[written:]
    put(script)
    assert line(remote)==b'ready'
    send(remote,{name:[hashlib.sha256(data).hexdigest(),len(data)] for name,data in files.items()})
    for data in files.values():
        put(data)
    assert line(remote,120)==b'idle'


def verify(d):
    assert d['desktop']==RELEASE and d['source']==BUILD and d['image']==IMAGE and d['bridge']==BRIDGE
    assert d['model']==MODEL and d['version']==VERSION and d['source_scope']=='friend_grant'
    assert d['buyer_initial']==d['public_listings']==d['cpu_receipts']==0
    assert d['orders']==d['attempts']==1 and d['read_back'] and d['closed_grants']==4
    assert d['temporary_removed'] and d['sandbox_database_removed'] and d['tunnels_closed']
    check_bill(d['bill'])
    ledger=d['ledger']
    charge=d['bill']['charge']
    assert ledger['spent']==str(charge) and ledger['market_fee_bps']==500 and ledger['mismatches']==0
    assert ledger['redeemed']==ledger['issued']==ledger['activated']==1
    assert ledger['job_held']==ledger['refund_held']=='0' and ledger['unit']=='usd-micro-v1'
    assert ledger['purchased_credited']=='10000000' and ledger['gift_credited']=='0'
    assert int(ledger['available'])==(10000000-charge)%10000 and int(ledger['refunded'])==(10000000-charge)//10000*10000
    print('PASS 128 signed Mac bridge → Linux User API → 9B mTLS Worker → original result and wallet',d['bill'])


def main():
    if not __debug__:raise RuntimeError('Assertions required')
    os.umask(0o077)
    if REC.exists():
        verify(read(REC))
        return
    if CLAIM.exists() or sys.argv[1:]!=['--live-9b']:
        raise RuntimeError('Live test not explicitly selected or original claim already exists')
    files=fixed_inputs()
    script=(HERE/'paired_node.py').read_bytes()
    ssh=connection()
    launch=shlex.join(['python3','-IBu','-c',LOADER,str(len(script)),hashlib.sha256(script).hexdigest()])
    with kit() as (bridge,unpacked),ExitStack() as stack:
        cluster,name,url,db=stack.enter_context(pilot())
        issuer=stack.enter_context(DISCOVERY())
        for port in [cluster.port,urlsplit(issuer).port]:
            stack.enter_context(forward(ssh,port))
        with sp.Popen([*ssh,HOST,launch],stdin=sp.PIPE,stdout=sp.PIPE,bufsize=0) as remote:
            try:
                transmit(remote,script,files)
                data=exercise(remote,ssh,unpacked,bridge,db,cluster,name,url,issuer)
            finally:
                remote.stdin.close()
                if remote.poll() is None:
                    remote.wait(timeout=160)
                if CLAIM.exists():
                    count=cluster.sql(name,'SELECT count(*) FROM personal_trial_holds')
                    print('Sandbox order count:',count,flush=True)
                    if remote.returncode==0:
                        assert count=='1'
    data.update(image=IMAGE,bridge=BRIDGE,desktop=RELEASE,source=BUILD,model=MODEL,version=VERSION,
        sandbox_database_removed=True,tunnels_closed=True,
        components={name:hashlib.sha256(v).hexdigest() for name,v in files.items()},
        test_client=sha(DRIVER),test_control=sha(Path(__file__)),test_node=sha(HERE/'paired_node.py'),
        scope='Flutter test driver with signed bridge and sandbox voucher CLI, temporary native Linux API and meter, test OIDC handoff, dedicated PostgreSQL, SSH loopbacks. No interactive desktop, merchant payment or payout.')
    verify(data)
    with REC.open('x') as f:
        json.dump(data,f,indent=2)
        f.write('\n')


if __name__=='__main__':
    main()
