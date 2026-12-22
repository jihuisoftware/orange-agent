#!/usr/bin/env python3
"""Explicit private workspace transfer. No shell, directory traversal or implicit retry."""
import argparse
from contextlib import contextmanager
import fcntl
import hashlib
import http.client
import ipaddress
import json
import os
from pathlib import Path
import re
import secrets
import ssl
import stat
import sys
import tempfile
import time
import tomllib
from urllib.parse import urlsplit
import uuid

PROTOCOL = 'orange-owned-workspace-v3'
PROFILE = 'wasmi-2.0.6-pure-frame-v1'
RUST_VM = 'rustc-1.97.1-kvm-v1:'
CARGO_PIN = 'bbf92a2eca027b5a06220515484d9a1b0572879dafbb9b7ab5f81b0d40dc1f74'
CARGO_PROFILE = 'cargo-1.97.1-kvm-v2:'+CARGO_PIN
ARCHIVES={
    "itoa-1.0.18": "8f42a60cbdf9a97f5d2305f08a87dc4e09308d1276d28c869c684d7777685682",
    "form_urlencoded-1.2.2": "cb4cb245038516f5f85277875cdaa4f7d2c9a0fa0468de06ed190163b1581fcf",
    "percent-encoding-2.3.2": "9b4f627cb1b25917193a259e49bdad08f671f8d9708acfd5fe0a8c1455d87220",
    "ryu-1.0.23": "9774ba4a74de5f7b1c1451ed6cd5285a32eddb5cccb8cc655a4e50009e06477f",
    "memchr-2.8.3": "cf8baf1c55e62ffcace7a9f06f4bd9cd3f0c4beb022d3b367256b91b87513d98",
    "base64-0.22.1": "72b3254f16251a8381aa12e40e3c4d2f0199f8c6508fbecb9d91f575e0fbb8c6",
    "fnv-1.0.7": "3f9eec918d3f24069decb9af1554cad7c880e2da24a9afd88aca000531ab82c1"
}


def check(ok, message):
    if not ok:
        raise ValueError(message)


def wire(value):
    return json.dumps(value, ensure_ascii=False, separators=(',', ':')).encode()


def sha(data):
    return hashlib.sha256(data).hexdigest()


def fingerprint(w):
    return sha(wire([PROTOCOL, w]))


def proof(w, action):
    return sha(wire([PROTOCOL, fingerprint(w), action]))


def read_file(root, name, limit=65536, private=False):
    parts = name.split('/')
    check(1 <= len(parts) <= 8 and len(name) <= 160 and
          all(re.fullmatch(r'[A-Za-z0-9_-][A-Za-z0-9_.-]*', p) for p in parts), 'invalid virtual file name')
    check(root.is_absolute() and root.resolve() == root, 'select a canonical folder')
    flags = os.O_RDONLY | os.O_NOFOLLOW
    fd = os.open(root, flags | os.O_DIRECTORY)
    try:
        for part in parts[:-1]:
            sub = os.open(part, flags | os.O_DIRECTORY, dir_fd=fd)
            os.close(fd)
            fd = sub
        with os.fdopen(os.open(parts[-1], flags | os.O_NONBLOCK, dir_fd=fd), 'rb') as stream:
            meta = os.fstat(stream.fileno())
            check(stat.S_ISREG(meta.st_mode) and meta.st_nlink == 1 and meta.st_size <= limit,
                  'not a bounded regular file')
            if private:
                check(meta.st_uid == os.getuid() and meta.st_mode & 0o077 == 0, 'not private')
            data = stream.read(limit + 1)
            check(len(data) == meta.st_size <= limit, 'file changed')
            return data
    finally:
        os.close(fd)


def save(root, job):
    with tempfile.NamedTemporaryFile(dir=root, delete=False) as out:
        out.write(wire(job))
        out.flush()
        os.fsync(out.fileno())
    os.replace(out.name, root/'state.json')
    fd = os.open(root, os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


@contextmanager
def locked(root):
    check(root.resolve() == root and root.is_dir() and root.stat().st_uid == os.getuid()
          and not root.stat().st_mode & 0o077, 'private local state required')
    with os.fdopen(os.open(root/'lock', os.O_NOFOLLOW | os.O_CREAT | os.O_WRONLY, 0o600), 'w') as f:
        fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield


def address(offer, expected, device):
    addr = urlsplit(expected)
    ip = ipaddress.IPv4Address(addr.hostname)
    check(any(ip in ipaddress.ip_network(net) for net in ('10.0.0.0/8', '172.16.0.0/12',
          '192.168.0.0/16', '127.0.0.0/8')) and addr.port and expected == f'https://{ip}:{addr.port}'
          and offer['endpoint'] == expected and offer['protocol'] == 'orange-owned-text-v1'
          and sha(bytes.fromhex(offer['cert_hex'])) == device == offer['device'], 'device mismatch')
    return addr


def send(job, method, path, value=None, pairing=False):
    offer = job['offer']
    w = job['workspace']
    addr = address(offer, job['endpoint'], w['device'])
    cert = bytes.fromhex(offer['cert_hex'])
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.load_verify_locations(cadata=cert)
    conn = http.client.HTTPSConnection(addr.hostname, addr.port, context=ctx, timeout=15)
    try:
        conn.connect()
        check(conn.sock.getpeercert(binary_form=True) == cert, 'device certificate changed')
        headers = {'Content-Type': 'application/octet-stream' if isinstance(value, bytes) else 'application/json'}
        if not pairing:
            headers['Authorization'] = 'Bearer ' + job['key']
        body = value if value is None or isinstance(value, bytes) else wire(value)
        conn.request(method, path, headers=headers, body=body)
        response = conn.getresponse()
        check(response.status in (200, 204) and response.getheader('Cache-Control') == 'no-store',
              'request refused or unavailable')
        if response.status == 204:
            return None
        data = response.read(262145)
        check(len(data) <= 262144, 'response too large')
        r = json.loads(data)
        if not pairing:
            check(r['peer'] == w['peer'] and r['id'] == w['id'] and r['device'] == w['device']
                  and r['fingerprint'] == fingerprint(w), 'receipt binding changed')
            check(r['state'] in ('uploading', 'queued', 'running', 'completed', 'unknown',
                  'failed', 'deleted', 'expired'), 'unknown receipt')
            if r['state'] == 'completed':
                check(isinstance(r['result'], str) and 0 < len(r['result'].encode()) <= 32768
                      and sha(r['result'].encode()) == r['sha256'] and w['required'] in r['result']
                      and int(time.time()) < r['expires'] <= w['deadline'] + 86400, 'unverified result')
            else:
                check(r['result'] is None and r['sha256'] is None, 'unexpected result')
        return r
    finally:
        conn.close()


def spec(name, data):
    return dict(name=name, bytes=len(data), sha256=sha(data))


def cargo_files(root):
    """Re-enumerate every time, including a fresh scan before showing a result."""
    config=tomllib.loads(read_file(root,'Cargo.toml').decode())
    policy=config.get('workspace',{})
    check(isinstance(policy,dict) and 'exclude' not in policy,'invalid layout')
    members=[''] if 'package' in config else []
    paths={'Cargo.lock'}
    remaining=512
    def children(directory):
        nonlocal remaining
        check(directory.resolve(strict=True)==directory and directory.is_dir(),'invalid directory')
        with os.scandir(directory) as nodes:
            for row in nodes:
                remaining-=1
                check(remaining>=0 and not row.is_symlink(),'invalid or excessive input')
                yield row
    def scan(directory):
        for row in children(directory):
            if row.is_dir(follow_symlinks=False):
                check(len(Path(row.path).relative_to(root).parts)<8,'deep directory')
                scan(Path(row.path))
            else:
                check(row.is_file(follow_symlinks=False) and row.name.endswith('.rs'),'unexpected file')
                paths.add(Path(row.path).relative_to(root).as_posix())
                check(len(paths)<96,'too many files')
    def valid(path):
        return 1<=len(path.split('/'))<=5 and all(re.fullmatch(r'[A-Za-z0-9_-][A-Za-z0-9_.-]*',p)
            and p not in ('src','tests','target','out','vendor','cargo','pubcache') for p in path.split('/'))
    for member in policy.get('members',[]):
        if member=='.' and '' in members:continue
        if member.endswith('/*'):
            prefix=member[:-2]
            check(valid(prefix),'invalid wildcard')
            names=[prefix+'/'+row.name for row in children(root/prefix)]
            check(names,'empty wildcard')
        else:names=[member]
        for name in names:
            check(valid(name) and len(members)<16 and name+'/' not in members,'invalid package')
            members.append(name+'/')
    check(members,'no packages')
    for name in members:
        if name:paths.add(name+'Cargo.toml')
        read_file(root,name+'Cargo.toml')
        check(not os.path.lexists(root/name/'build.rs'),'build script')
        scan(root/name/'src')
        check(any(name+'src/'+f in paths for f in ('main.rs','lib.rs')),'expected default Rust target')
        check(not any(p.startswith(name+'src/bin/') for p in paths),'extra binary target')
        if os.path.lexists(root/name/'tests'):scan(root/name/'tests')
    for item in tomllib.loads(read_file(root,'Cargo.lock').decode())['package']:
        if 'source' in item:
            key=item['name']+'-'+item['version']
            check(key in ARCHIVES and item['source']=='registry+https://github.com/rust-lang/crates.io-index'
                  and item.get('checksum')==ARCHIVES[key],'unsupported dependency')
    check(len(paths)<96,'too many files')
    return sorted(paths)


def cargo_verdict(body):
    check(set(body)=={'version','verdict','log','passed','failed','ignored','compile_exit','test_exit'}
          and body['version']==2 and isinstance(body['log'],str) and 0<len(body['log'].encode())<=8192,
          'invalid cargo report')
    c,t=body['compile_exit'],body['test_exit']
    numbers=[body[k] for k in ('passed','failed','ignored')]
    check(all(type(n)==int and 0<=n<=8192 for n in numbers),'invalid counts')
    if (c,t)==(101,-1):
        check(numbers==[0,0,0] and body['verdict']=='compile_error','invalid build failure')
        return
    check(c==0 and t in (0,101),'invalid exits')
    scores=re.findall(r'^test result: (?:ok|FAILED)\. (\d+) passed; (\d+) failed; (\d+) ignored; 0 measured; 0 filtered out;',body['log'],re.M)
    check(scores and [sum(map(int,column)) for column in zip(*scores)]==numbers,'inconsistent results')
    passed,failed,ignored=numbers
    verdict='test_failed' if failed else 'incomplete' if not passed or ignored else 'passed'
    check(verdict==body['verdict'] and (t==0)==(failed==0),'invalid verdict')


def snapshot(job):
    w = job['workspace']
    if w['profile']==CARGO_PROFILE:
        check(cargo_files(Path(job['root']))==[f['name'] for f in w['files']],'Cargo inputs changed')
    path = Path(job['module'])
    blobs = [read_file(path.parent, path.name)]
    blobs.extend(read_file(Path(job['root']), f['name']) for f in w['files'])
    expected = [w['module'], *w['files']]
    for f, data in zip(expected, blobs, strict=True):
        check(f == spec(f['name'], data), 'selected input changed')
    return blobs


def prepare(root, opts):
    offer = json.loads(read_file(opts.offer.parent, opts.offer.name, 24000, private=True))
    address(offer, opts.endpoint, opts.device)
    if opts.cargo_vm is not None:
        check(opts.cargo_vm==CARGO_PIN and not opts.files and not opts.require,'expected pinned Cargo profile')
        opts.files=cargo_files(opts.source)
    check(1 <= len(opts.files) <= (95 if opts.cargo_vm else 16) and len(set(opts.files)) == len(opts.files)
          and 'program.wasm' not in opts.files, 'select one to sixteen different files')
    check(not root.is_relative_to(opts.source) and not opts.source.is_relative_to(root)
          and not opts.offer.is_relative_to(opts.source), 'separate private state and offer from source')
    if opts.cargo_vm is not None:
        profile=CARGO_PROFILE
        entry='Cargo.toml'
        opts.module=opts.source/entry
        code=read_file(opts.source,entry)
    elif opts.rust_vm is not None:
        check(re.fullmatch(r'[0-9a-f]{64}',opts.rust_vm) and not opts.require,'invalid Rust VM pin or text check')
        check(all(n.startswith('src/') and n.endswith('.rs') and n!='src/lib.rs'
                  and not any(part.endswith('.rs') for part in n.split('/')[:-1])
                  for n in opts.files),'select only additional Rust source files')
        profile=RUST_VM+opts.rust_vm
        entry='src/lib.rs'
        opts.module=opts.source/entry
        code=read_file(opts.source,entry)
        check(len(code)>=8,'missing crate root')
    else:
        profile=PROFILE
        entry='program.wasm'
        code=read_file(opts.module.parent,opts.module.name)
        check(code.startswith(bytes.fromhex('0061736d01000000')), 'expected a WebAssembly module')
    contents=[read_file(opts.source,name) for name in opts.files]
    files=[spec(name,content) for name,content in zip(opts.files,contents,strict=True)]
    if opts.rust_vm is not None or opts.cargo_vm is not None:
        for content in [code,*contents]:
            check(b'\0' not in content,'not a text source')
            content.decode('utf-8')
    check(sum(f['bytes'] for f in files) <= (2097152-len(code) if opts.cargo_vm else 262144), 'snapshot exceeds budget')
    t = int(time.time())
    check(offer['expires'] > t + 10 and 0 <= opts.delay <= 82800, 'expired or invalid window')
    check(len(opts.require.encode()) <= 160 and opts.require.isprintable() or not opts.require, 'invalid check')
    check(not opts.require or opts.require.strip(), 'empty check')
    w = dict(id=str(uuid.uuid4()), peer=str(uuid.uuid4()), device=opts.device, profile=profile,
             module=spec(entry, code), files=files, required=opts.require,
             approve_by=min(t+115, offer['expires']), start_at=t+opts.delay, deadline=t+opts.delay+3600)
    job = dict(phase='review', offer=offer, endpoint=opts.endpoint, key=secrets.token_hex(32),
               workspace=w, root=str(opts.source), module=str(opts.module), fingerprint=fingerprint(w))
    save(root, job)
    return dict(endpoint=opts.endpoint, workspace=w, upload=proof(w, 'upload'))


def route(job):
    return '/v3/workspaces/' + job['workspace']['id']


def upload(root, job, token, limit):
    w = job['workspace']
    check(token == proof(w, 'upload') and job['phase'] in ('review', 'begin_pending', 'uploading'),
          'invalid transfer or already committed')
    data = snapshot(job)
    if job['phase'] == 'review':
        check(int(time.time()) < w['approve_by'], 'review expired')
        job['phase'] = 'pair_pending'
        save(root, job)
        pair = dict(device=w['device'], peer=w['peer'], code=job['offer']['code'],
                    verifier=sha(job['key'].encode()))
        r = send(job, 'POST', '/v1/pair', pair, pairing=True)
        check(r['device'] == w['device'] and r['peer'] == w['peer']
              and r['protocol'] == 'orange-owned-text-v1', 'pairing failed')
        del job['offer']['code']
        job['phase'] = 'begin_pending'
        save(root, job)
        r = send(job, 'POST', '/v3/workspaces', dict(workspace=w, approval=token))
    else:
        r = send(job, 'GET', route(job))
    check(r['state'] == 'uploading', 'not accepting parts')
    job['phase'] = 'uploading'
    save(root, job)
    count = 0
    for index, blob in enumerate(data):
        if index in r['received']:
            continue
        if count == limit:
            break
        r = send(job, 'PUT', route(job)+'/parts/'+str(index), blob)
        check(index in r['received'], 'unconfirmed upload')
        count += 1
    view = dict(id=w['id'], uploaded=count, received=r['received'], expires=r['expires'])
    if sorted(r['received']) == list(range(len(data))):
        snapshot(job)
        job['phase'] = 'ready'
        save(root, job)
        view.update(execute=proof(w, 'execute'), workspace=w, endpoint=job['endpoint'])
    return view


def act(root, job, options):
    op = options.action
    if op == 'upload':
        if options.limit is None:options.limit=96 if job['workspace']['profile']==CARGO_PROFILE else 17
        check(1 <= options.limit <= (96 if job['workspace']['profile']==CARGO_PROFILE else 17), 'invalid part count')
        return upload(root, job, options.approve, options.limit)
    if op == 'revoke':
        check(job['phase'] != 'review', 'no paired device')
        job['phase'] = 'revoking'
        save(root, job)
        check(send(job, 'DELETE', '/v1/device') is None, 'revoke failed')
        save(root, {'phase':'revoked'})
        return {'state':'revoked'}
    check(job['phase'] not in ('review','pair_pending','revoking'), 'no active workspace')
    if op == 'delete':
        job['phase'] = 'deleting'
        save(root, job)
        r = send(job, 'DELETE', route(job))
        check(r['state']=='deleted', 'deletion not confirmed')
        job['phase'] = 'deleted'
        save(root, job)
        return {'state':'deleted'}
    check(job['phase'] not in ('deleting','deleted'), 'workspace closed')
    w = job['workspace']
    if op == 'execute':
        check(job['phase']=='ready' and options.approve == proof(w, 'execute'), 'approval expired or consumed')
        snapshot(job)
        job['phase'] = 'unconfirmed'
        save(root, job)
        r = send(job, 'POST', route(job)+'/commit', dict(approval=options.approve))
    else:
        r = send(job, 'GET', route(job))
    if r['state'] not in ('uploading',):
        job['phase'] = r['state']
        save(root, job)
    view = dict(state=r['state'], id=w['id'], received=r['received'], expires=r['expires'])
    if r['state']=='completed':
        snapshot(job)
        view.update(sha256=r['sha256'], result=r['result'])
        if w['profile']==CARGO_PROFILE:
            report=json.loads(r['result'])
            cargo_verdict(report)
            view.update(verdict=report['verdict'],tests_passed=report['verdict']=='passed')
        elif w['profile'].startswith(RUST_VM):
            report=json.loads(r['result'])
            check(set(report)=={'version','verdict','log'} and report['version']==1 and
                  report['verdict'] in ('passed','test_failed','compile_error','incomplete')
                  and isinstance(report['log'],str),'invalid Rust test report')
            view.update(verdict=report['verdict'],tests_passed=report['verdict']=='passed')
        if op=='export':
            check(options.sha256==r['sha256'], 'wrong result digest')
            target=root/'result.txt'
            with target.open('xb') as f:
                f.write(r['result'].encode())
                f.flush()
                os.fsync(f.fileno())
            view.pop('result')
            view['exported']=str(target)
    else:
        check(op!='export','no complete result')
    return view


def main():
    os.umask(0o077)
    parser=argparse.ArgumentParser()
    parser.add_argument('state',type=Path)
    sub=parser.add_subparsers(dest='action',required=True)
    review=sub.add_parser('prepare')
    choice=review.add_mutually_exclusive_group(required=True)
    choice.add_argument('--module',type=lambda p: Path(p).absolute())
    choice.add_argument('--rust-vm',metavar='SHA256',help='owner-approved KVM profile. Includes src/lib.rs and selected .rs files')
    for key in ['offer','source']:
        review.add_argument('--'+key,type=lambda p: Path(p).absolute(),required=True)
    choice.add_argument('--cargo-vm',metavar='SHA256',help='preview the entire supported offline Cargo workspace')
    review.add_argument('--endpoint',required=True)
    review.add_argument('--device',required=True)
    review.add_argument('--delay',type=int,default=0)
    review.add_argument('--require',default='')
    review.add_argument('files',nargs='*')
    transfer=sub.add_parser('upload')
    transfer.add_argument('--approve',required=True)
    transfer.add_argument('--limit',type=int)
    sub.add_parser('execute').add_argument('--approve',required=True)
    sub.add_parser('result')
    sub.add_parser('export').add_argument('--sha256',required=True)
    sub.add_parser('delete')
    sub.add_parser('revoke')
    opts=parser.parse_args()
    root=opts.state.absolute()
    if opts.action=='prepare':
        root.mkdir(mode=0o700)
    with locked(root):
        if opts.action=='prepare':
            result=prepare(root,opts)
        else:
            job=json.loads(read_file(root,'state.json',65536,private=True))
            check(job.get('phase')!='revoked' and job['fingerprint']==fingerprint(job['workspace']), 'private state changed')
            result=act(root,job,opts)
    print(json.dumps(result,ensure_ascii=True))


if __name__=='__main__':
    try:
        main()
    except (OSError, ValueError, TypeError, KeyError, http.client.HTTPException) as e:
        sys.exit('Operation not confirmed. Inspect the original workspace. '+type(e).__name__)
