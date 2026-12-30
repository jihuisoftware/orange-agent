"""Real private agentd IPC and SQLite, deterministic Unix model transport only."""
import argparse
from http.server import BaseHTTPRequestHandler
import json
import os
from pathlib import Path
import secrets
import select
import socketserver
import subprocess
import tempfile
import threading
import time


def check(binary, root, desktop, continuity=False):
    service = root / 'service'
    service.mkdir(mode=0o700)
    credential = secrets.token_hex(32)
    requests = []
    released = threading.Event()
    private = []
    pin = dict(model_version='fixture-mission', model_sha256='1'*64,
               executable_sha256='2'*64, instance_id='test-local')
    for name, value in {
        'profile.json': json.dumps(dict(pin, protocol=1, context_tokens=8192, runtime_directory=str(service))),
        'process.json': json.dumps(dict(pin, phase='ready', cpu_only=True)),
        'api.key': credential,
    }.items():
        path = service / name
        path.write_text(value)
        path.chmod(0o600)

    class Transport(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def reply(self, value, kind='application/json'):
            assert self.headers['Authorization'] == 'Bearer '+credential
            body = (value if isinstance(value, str) else json.dumps(value)).encode()
            self.send_response(200)
            self.send_header('Content-Type', kind)
            self.send_header('Content-Length', str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):
            assert self.path == '/health'
            self.reply({'status': 'ok'})

        def do_POST(self):
            request = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
            if 'GARDEN742' in json.dumps(request):
                private.append(self.path)
            if self.path.endswith('/input_tokens'):
                return self.reply({'input_tokens': 60})
            assert self.path == '/v1/chat/completions' and not request.get('tools')
            text = json.dumps(request['messages'], ensure_ascii=False)
            requests.append(text)
            continued = 'D64' in text
            if continued:
                assert released.wait(20), 'desktop did not exit'
            elif len(requests) in (5,6):
                # Lose the reply after receiving the request.
                self.close_connection=True
                return
            response = '结论 D64 核对完成' if continued else ['方案\nprice: 10', 'missing heading', '风险\nprice: 20',
                        '结论 [proposal] [audit] 价格存在分歧'][len(requests)-1]
            event = dict(id='fixture', choices=[dict(index=0,delta=dict(content=response),finish_reason='stop')],
                         usage=dict(prompt_tokens=60,completion_tokens=20))
            self.reply('data: '+json.dumps(event)+'\n\ndata: [DONE]\n\n','text/event-stream')

    socket = service / 'engine.sock'
    transport = socketserver.UnixStreamServer(str(socket), Transport)
    socket.chmod(0o600)
    worker = threading.Thread(target=transport.serve_forever, daemon=True)
    worker.start()
    env = {'HOME':str(root),'PATH':'/usr/bin:/bin'}
    daemon = None
    instance = None

    def call(op, error=None, **fields):
        request = dict(instance=instance,command=dict(op=op,**fields))
        result = subprocess.run([binary,'client',root], env=env,cwd=root,
                                input=json.dumps(request),text=True,capture_output=True,timeout=15)
        assert result.returncode==0, (op,result.stderr[:128])
        frame = json.loads(result.stdout)
        assert frame['error'] == error, (op, frame['error'])
        if op != 'status':
            assert frame['instance'] == instance
        return frame if op == 'status' else frame['value']

    def start(enabled=True):
        nonlocal daemon,instance
        daemon = subprocess.Popen([binary,'serve',root,'--local']+(['--missions'] if enabled else []),
                                  cwd=root,env=env,stdout=subprocess.PIPE,stderr=subprocess.PIPE)
        if not select.select([daemon.stdout],[],[],15)[0] or not daemon.stdout.readline().startswith(b'orange-agentd ready'):
            raise RuntimeError('private daemon failed '+(daemon.stderr.read(128).decode() if daemon.poll() is not None else 'timeout'))
        instance = None
        info = call('status')
        instance = info['instance']
        assert info['value']['missions'] == enabled

    def stop():
        if daemon and daemon.poll() is None:
            daemon.terminate()
            daemon.wait(timeout=15)

    def await_state(expected):
        for _ in range(80):
            row = call('inspect_mission',id=mid)
            if row['state'] == expected:
                return row
            time.sleep(.1)
        raise AssertionError((expected,row['state'],row['hold'],len(requests)))

    def change(m,action,**fields):
        return call('control_mission',id=mid,revision=m['revision'],action=action,**fields)

    try:
        start(False)
        call('delegated_missions',error='MISSIONS_DISABLED')
        stop()
        start()
        call('suspend')
        offer = call('preview_mission',objective='比较两个方案的报价')
        mid = offer['plan']['id']
        assert not requests and call('delegated_missions') == []
        call('delegate_mission',ticket=offer['ticket'])
        call('delegate_mission',ticket=offer['ticket'],error='APPROVAL_INVALID')
        duplicate = call('preview_mission',objective='比较两个方案的报价')
        call('delegate_mission',ticket=duplicate['ticket'],error='MISSION_ALREADY_LINKED')
        assert not requests
        call('resume')
        # Every client exits after its command. The daemon alone owns the loop.
        failed = await_state('failed')
        assert len(requests)==2 and 'price: 10' not in requests[1]
        adjusted = change(failed,'preview_replan')
        change(failed,'apply_replan',proof=adjusted['proof'])
        assert len(requests)==2
        stop()
        start()
        paused = await_state('paused')
        assert paused['spent']==40 and paused['steps'][0]['attempts']==1
        change(paused,'resume')
        review = await_state('review')
        assert review['spent']==80 and len(requests)==4
        assert 'price: 10' in requests[-1] and 'price: 20' in requests[-1]
        assert review['conflicts'] and review['budget']==offer['plan']['budget']
        assert change(review,'accept_conflicts')['state']=='accepted'
        assert len(requests)==4
        lost = call('preview_mission',objective='中断后核对原任务')
        mid = lost['plan']['id']
        call('delegate_mission',ticket=lost['ticket'])
        row = await_state('uncertain')
        for _ in range(30):
            if row['can_end_uncertain']:
                break
            time.sleep(.1)
            row = call('inspect_mission', id=mid)
        assert row['can_end_uncertain'] and len(requests)==5
        stop()
        start()
        row = await_state('uncertain')
        ended = change(row,'end_uncertain')
        assert ended['state']=='cancelled' and ended['spent']==row['spent']>0
        assert ended['steps'][0]['state']=='uncertain' and len(requests)==5
        if desktop:
            for phase in ('submit','reopen'):
                print('Studio handoff',phase,flush=True)
                ui = subprocess.run(['flutter','--no-version-check','--suppress-analytics','test','--no-pub',
                    '--reporter','expanded','acceptance/linked_service_test.dart'],
                    cwd=Path(__file__).resolve().parents[1]/'apps/desktop', timeout=480,
                    env=dict(os.environ, ORANGE_OWNED_FIXTURE=str(root.parent), OA_DELEGATION='1',
                             ORANGE_OWNED_BRIDGE=os.environ['ORANGE_GOAL_BRIDGE'], ORANGE_LINK_CASE=phase),
                    capture_output=True,text=True)
                if ui.returncode or 'LINKED_MISSION '+phase+' verified' not in ui.stdout:
                    raise AssertionError((ui.stdout+ui.stderr)[-3800:])
                if phase=='submit':
                    for _ in range(80):
                        if len(requests)>=6:
                            break
                        time.sleep(.1)
                    assert len(requests)==6
                    stop()
                    start()
            assert len(requests)==6
            print('PASS linked mission original_session=true clients=2 daemon_restarted=true requests=1 archive=denied')
        if continuity:
            before=len(requests)
            for phase in ('submit','reopen'):
                ui=subprocess.run(['flutter','--no-version-check','--suppress-analytics','test','--no-pub',
                    '--reporter','expanded','acceptance/mission_continuity_test.dart'],
                    cwd=Path(__file__).resolve().parents[1]/'apps/desktop',timeout=480,
                    env=dict(os.environ,ORANGE_OWNED_FIXTURE=str(root.parent),ORANGE_LINK_CASE=phase),
                    capture_output=True,text=True)
                if phase=='submit':
                    released.set()
                if ui.returncode or 'MISSION_CONTINUITY '+phase+' verified' not in ui.stdout:
                    raise AssertionError((ui.stdout+ui.stderr)[-3500:])
                if phase=='submit':
                    [mid]=[r['id'] for r in call('delegated_missions') if 'D64' in r['title']]
                    row=await_state('review')
                    assert len(row['steps'])==6 and row['spent']==120 and 'local_checks' not in row
                    assert len(requests)==before+6 and all('D64' in msg for msg in requests[before:])
                    stop()
                    start()
            assert len(requests)==before+6 and not private
            assert call('inspect_mission',id=mid)['state']=='accepted'
            print('PASS continuity steps=6 desktop_exit=true replay=0 memory_in_ipc=false stale=denied fresh=accepted model=fixture')
        health=json.loads(subprocess.check_output([binary,'health',root],env=env,cwd=root,timeout=12))
        assert health['instance']==instance and health['local']=='attached' and health['missions_enabled']
        assert 'jobs' not in health and 'model' not in health
        stale = subprocess.run([binary,'stop',root,'00000000-0000-0000-0000-000000000001'],
                               env=env,cwd=root,capture_output=True,timeout=12)
        assert stale.returncode and b'STALE_INSTANCE' in stale.stderr
        assert call('status')['instance']==instance
        subprocess.run([binary,'stop',root,instance],env=env,cwd=root,check=True,timeout=15)
        assert daemon.wait(timeout=12)==0 and not (root/'agent.sock').exists()
        print('PASS health minimal=true stale_stop=denied shutdown=clean')
        print('PASS interrupted attempts=1 restart=true end=cancelled receipt=uncertain replay=0')
        print('PASS agentd clients=short-lived approval=single-use resumed=paused attempts=1/2/1 conflicts=preserved budget=80/1024 model=fixture')
    finally:
        stop()
        transport.shutdown()
        transport.server_close()
        worker.join(timeout=3)


if __name__ == '__main__':
    if not __debug__:
        raise SystemExit('Assertions required')
    cli = argparse.ArgumentParser()
    cli.add_argument('--daemon', required=True, type=Path)
    cli.add_argument('--desktop',action='store_true')
    cli.add_argument('--continuity',action='store_true')
    args=cli.parse_args()
    with tempfile.TemporaryDirectory(prefix='oa-goal-',dir='/private/tmp') as tmp:
        profile = Path(tmp)/'client'
        profile.mkdir(mode=0o700)
        check(args.daemon.resolve(strict=True),profile,args.desktop,args.continuity)
