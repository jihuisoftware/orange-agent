#!/usr/bin/env python3
"""One private, user-reviewed text invocation. No shell, listener or retry of POST."""
import argparse
import fcntl
import hashlib
import http.client
import ipaddress
import json
import os
from pathlib import Path
import secrets
import ssl
import sys
import tempfile
import time
from urllib.parse import urlsplit
import uuid

PROTOCOL = 'orange-owned-text-v1'
MODEL = '74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db'


def require(value, reason):
    if not value:
        raise ValueError(reason)


def wire(obj):
    return json.dumps(obj, ensure_ascii=False, separators=(',', ':')).encode()


def digest(data):
    return hashlib.sha256(data).hexdigest()


def check_endpoint(offer, address, device):
    addr = urlsplit(address)
    ip = ipaddress.IPv4Address(addr.hostname)
    private = any(ip in ipaddress.ip_network(n) for n in ('127.0.0.0/8', '10.0.0.0/8',
                                                          '172.16.0.0/12', '192.168.0.0/16'))
    require(private and addr.port and address == f'https://{ip}:{addr.port}' and
            offer['endpoint'] == address and offer['protocol'] == PROTOCOL and
            offer.get('backend') == 'nvidia-llama.cpp' and
            digest(bytes.fromhex(offer['cert_hex'])) == device == offer['device'], 'device mismatch')
    return addr


def request(job, method, path, data=None, pairing=False):
    offer = job['offer']
    addr = check_endpoint(offer, offer['endpoint'], job['question']['device'])
    cert = bytes.fromhex(offer['cert_hex'])
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    context.load_verify_locations(cadata=cert)
    conn = http.client.HTTPSConnection(addr.hostname, addr.port, context=context, timeout=12)
    try:
        conn.connect()
        require(conn.sock.getpeercert(binary_form=True) == cert, 'certificate changed')
        headers = {'Content-Type': 'application/json'}
        if not pairing:
            headers['Authorization'] = 'Bearer ' + job['key']
        conn.request(method, '/v1/'+path, body=wire(data) if data else None, headers=headers)
        response = conn.getresponse()
        require(response.status in (200, 204) and response.getheader('Cache-Control') == 'no-store',
                'node rejected request: '+str(response.status))
        if response.status == 204:
            return None
        return json.loads(response.read(131073))
    finally:
        conn.close()


def save(root, job):
    with tempfile.NamedTemporaryFile(dir=root, delete=False) as out:
        out.write(wire(job))
        out.flush()
        os.fsync(out.fileno())
    os.replace(out.name, root/'job.json')
    fd = os.open(root, os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def prepare(root, options):
    path = options.offer
    require(not path.is_symlink() and path.is_file() and path.stat().st_uid == os.getuid()
            and not path.stat().st_mode & 0o077 and path.stat().st_size <= 24000, 'private offer required')
    offer = json.loads(path.read_bytes())
    check_endpoint(offer, options.endpoint, options.device)
    now = int(time.time())
    text = sys.stdin.buffer.read(3001).decode()
    require(text.strip() and len(text.encode()) <= 3000 and '\x00' not in text, 'invalid prompt')
    require(offer['expires'] > now+10, 'offer expired')
    question = dict(id=str(uuid.uuid4()), device=offer['device'], peer=str(uuid.uuid4()),
                    purpose='answer-text-on-own-device', backend=offer['backend'], model_sha256=MODEL,
                    text=text, max_tokens=128, expires=min(now+115, offer['expires']))
    approval = digest(wire([PROTOCOL, question]))
    job = dict(phase='review', question=question, approval=approval, offer=offer,
               key=secrets.token_hex(32))
    save(root, job)
    print(json.dumps(dict(question=question, endpoint=options.endpoint, approval=approval), ensure_ascii=True))


def inspect(job):
    q = job['question']
    row = request(job, 'GET', 'tasks/'+q['id'])
    require(all(row[k] == q[k] for k in ['device', 'peer', 'id']) and
            row['approval'] == job['approval'], 'receipt mismatch')
    return row


def submit(root, job, approval):
    q, offer = job['question'], job['offer']
    require(job['phase'] == 'review' and approval == job['approval'] == digest(wire([PROTOCOL, q]))
            and int(time.time()) < q['expires'] and q['model_sha256'] == MODEL, 'stale approval or replay')
    job.update(phase='pairing', started=int(time.time()))
    save(root, job)
    reply = request(job, 'POST', 'pair', dict(device=q['device'], peer=q['peer'], code=offer['code'],
                    verifier=digest(job['key'].encode())), pairing=True)
    require(reply['peer'] == q['peer'] and reply['device'] == q['device'] and
            reply['protocol'] == PROTOCOL and reply['model_sha256'] == MODEL and
            reply['backend'] == q['backend'], 'wrong node identity')
    del offer['code']
    job['phase'] = 'unconfirmed'
    save(root, job)
    request(job, 'POST', 'tasks', dict(question=q, approval=approval))
    deadline = time.monotonic()+165
    while time.monotonic() < deadline:
        row = inspect(job)
        if row['phase'] not in ('running', 'cancelling'):
            job.update(phase=row['phase'], finished=int(time.time()))
            del q['text']
            save(root, job)
            require(row['phase'] == 'completed' and row['result'], 'no confirmed result')
            return
        time.sleep(.4)
    raise ValueError('timed out, inspect the original task')


def main():
    os.umask(0o077)
    p = argparse.ArgumentParser()
    p.add_argument('directory', type=Path)
    sub = p.add_subparsers(dest='action', required=True)
    pre = sub.add_parser('prepare')
    pre.add_argument('--offer', type=Path, required=True)
    pre.add_argument('--endpoint', required=True)
    pre.add_argument('--device', required=True)
    sub.add_parser('run').add_argument('--approve', required=True)
    sub.add_parser('result')
    sub.add_parser('revoke')
    args = p.parse_args()
    root = args.directory.absolute()
    if args.action == 'prepare':
        root.mkdir(mode=0o700)
    require(root.resolve() == root and root.stat().st_uid == os.getuid() and
            not root.stat().st_mode & 0o077, 'private state required')
    with (root/'lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if args.action == 'prepare':
            return prepare(root, args)
        job = json.loads((root/'job.json').read_bytes())
        if args.action == 'run':
            submit(root, job, args.approve)
        elif args.action == 'result':
            row = inspect(job)
            print(json.dumps(dict(phase=row['phase'], started=job.get('started'),
                                  finished=job.get('finished'), result=row['result']), ensure_ascii=True))
        else:
            require(request(job, 'DELETE', 'device') is None, 'revoke not confirmed')
            save(root, {'phase':'revoked'})
            print('revoked')


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, KeyError, TypeError, http.client.HTTPException) as error:
        sys.exit('No confirmed action. Check the original task. '+type(error).__name__)
