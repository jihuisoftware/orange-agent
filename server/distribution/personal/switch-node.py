#!/usr/bin/env python3
"""Offline transition from a previous development kit. Does not manage systemd."""
import argparse
import fcntl
import hashlib
import os
from pathlib import Path
import sqlite3
import stat
import sys
import tempfile
from contextlib import closing

OLD = {'node':'2e1de0149c43d76aa7d1731880bffa45f1274da98e6e335bd2ed179dab9aaf67',
       'linux-node.py':'720c0695455996f9b4d22ecb013b55153553fec7a599bd767a165bb582358cdd'}
V2 = {'node':'3e5d9f665e6d014ff0052358e459ee5be465b8c74307bc156ace24bff95d1601',
       'linux-node.py':'d0653de1748a2ed3680036b8fb0213c85a9aeb33dadb0983fb65ae276eec20a8'}


V3 = {'node':'3c9596913c922d0d2a18461eaa796965eb34676e21c7705458f0b778362aae4a',
       'linux-node.py':'adde343262233a24950e9eec4342c03e4c7a26aea6ea305c74a8ee499e2346a4'}
NEW = {'node': 'd1bc8bad0c78ae0d130dc2a231625d5eca0d086b66708e070ef91c36276a3083', 'linux-node.py': 'a86d59cd5ef6cc1ba21629e8adec32f1f486a4162009be6afb9006cb67fc4942'}
SOURCES = {'6ab6945':OLD,'625dbbe':V2,'0f3c179':V3}


def private(path):
    m=path.lstat()
    if path.resolve()!=path or not stat.S_ISDIR(m.st_mode) or m.st_uid!=os.getuid() or m.st_mode&0o077:
        raise ValueError('expected private installation directory')


def regular(path):
    m=path.lstat()
    if not stat.S_ISREG(m.st_mode) or m.st_nlink!=1 or m.st_uid!=os.getuid() or m.st_mode&0o022:
        raise ValueError('expected owner-controlled regular component')


def read(path, allowed):
    regular(path)
    if path.stat().st_size>64*1024*1024:
        raise ValueError('oversized component')
    data=path.read_bytes()
    if hashlib.sha256(data).hexdigest() not in allowed:
        raise ValueError('unreviewed component '+path.name)
    return data


def replace(path,data):
    with tempfile.NamedTemporaryFile(dir=path.parent,delete=False) as f:
        temp=Path(f.name)
        f.write(data)
        if path.name=='node':
            os.fchmod(f.fileno(),0o700)
        f.flush()
        os.fsync(f.fileno())
    try:
        os.replace(temp,path)
        fd=os.open(path.parent,os.O_DIRECTORY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)
    finally:
        temp.unlink(missing_ok=True)


def idle(state, changing_authority=False):
    if (state/'owner.sock').exists() or (state/'pair.json').exists():
        raise ValueError('stop the service and clear outstanding pairing first')
    for filename in ('node.sqlite','broker.sqlite'):
        regular(state/filename)
        uri=(state/filename).as_uri()+'?mode=ro'
        with closing(sqlite3.connect(uri, uri=True)) as db:
            db.execute('PRAGMA trusted_schema=OFF')
            if filename=='broker.sqlite':
                if db.execute("SELECT state FROM slots").fetchall()!=[('idle',)]:
                    raise ValueError('device not released')
            else:
                if db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='workspaces'").fetchone():
                    if db.execute("SELECT 1 FROM workspaces WHERE state IN ('uploading','queued','running') OR manifest IS NOT NULL OR output IS NOT NULL").fetchone() or db.execute('SELECT 1 FROM workspace_parts').fetchone():
                        raise ValueError('remove remote workspaces before switching')
                if changing_authority and db.execute('SELECT 1 FROM peers WHERE revoked=0').fetchone():
                    raise ValueError('revoke existing pairings before changing optional permissions')
                if db.execute("SELECT count(*) FROM tasks WHERE state IN ('running','cancelling')").fetchone()!=(0,):
                    raise ValueError('unfinished task')
                if db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='scheduled_runs'").fetchone():
                    if db.execute("SELECT 1 FROM scheduled_runs WHERE state IN ('running','cancelling','queued') OR plan IS NOT NULL OR answer IS NOT NULL").fetchone():
                        raise ValueError('finish or cancel schedules and delete retained results before switching')


def switch(root,kit,direction,previous="6ab6945",workspaces=False,pool=False):
    old=SOURCES[previous]
    state=root/'state'
    private(root)
    private(state)
    regular(state/'node.lock')
    with (state/'node.lock').open('rb') as lock:
        fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
        flags=[(root/'allow-workspaces',workspaces),(root/'allow-pool',pool)]
        enabled=[]
        for flag,_ in flags:
            on=flag.exists() or flag.is_symlink()
            if on:
                permitted=[NEW['node']]
                if flag.name=='allow-workspaces' and old==V3:
                    permitted.append(old['node'])
                read(flag,{hashlib.sha256(n.encode()).hexdigest() for n in permitted})
            enabled.append(on)
        target_flags=[value and direction=='upgrade' for _,value in flags]
        idle(state,enabled!=target_flags)
        backup=root/('rollback-'+previous)
        current={k:read(root/k,{old[k],NEW[k]}) for k in old}
        if direction=='upgrade':
            incoming={k:read(kit/k,{NEW[k]}) for k in NEW}
            if all(hashlib.sha256(current[k]).hexdigest()==old[k] for k in old):
                backup.mkdir(mode=0o700,exist_ok=True)
                private(backup)
                for k in old:
                    if (backup/k).exists() or (backup/k).is_symlink():
                        read(backup/k,{old[k]})
                    else:
                        replace(backup/k,current[k])
        private(backup)
        saved={k:read(backup/k,{old[k]}) for k in old}
        target=incoming if direction=='upgrade' else saved
        for (flag,_),active in zip(flags,enabled):
            if active:
                flag.unlink()
        for k in ['node','linux-node.py']:
            if current[k]!=target[k]:
                if read(root/k,{old[k],NEW[k]})!=current[k]:
                    raise ValueError('installation changed')
                replace(root/k,target[k])
        for k,h in (NEW if direction=='upgrade' else old).items():
            read(root/k,{h})

        for (flag,_),enable in zip(flags,target_flags):
            if enable:
                replace(flag,NEW['node'].encode())


if __name__=='__main__':
    os.umask(0o077)
    if os.getuid()==0 or sys.platform!='linux':
        sys.exit('run as the Linux device owner')
    p=argparse.ArgumentParser()
    p.add_argument('direction',choices=('upgrade','rollback'))
    p.add_argument('--previous',required=True,choices=tuple(SOURCES))
    p.add_argument('--workspaces',action='store_true',help='opt in to isolated WebAssembly workspaces on upgrade')
    p.add_argument('--pool',action='store_true',help='opt in to private device pool on upgrade')
    args=p.parse_args()
    if args.direction=='rollback' and (args.workspaces or args.pool):p.error('rollback restores the safe defaults')
    switch(Path.home()/'.local/share/orange-personal',Path(__file__).resolve().parent,args.direction,args.previous,args.workspaces,args.pool)
    print('Verified offline switch. Service remains stopped.')
