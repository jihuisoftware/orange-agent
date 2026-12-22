"""Read-only verification of every registered OpenDAL root during handoff."""
from contextlib import contextmanager, ExitStack
import fcntl
import hashlib
import json
import os
import re
import stat
import uuid
from pathlib import Path
import subprocess
from urllib.parse import quote


def require(condition):
    if not condition:
        raise ValueError("Private object inventory incomplete, changed or unavailable. Keep both sides offline.")


def private(meta, directory=False):
    require(meta.st_uid == os.geteuid() and not meta.st_mode & 0o7077)
    if directory:
        require(stat.S_ISDIR(meta.st_mode))
    else:
        require(stat.S_ISREG(meta.st_mode) and meta.st_nlink == 1)


def signature(meta):
    return (meta.st_dev, meta.st_ino, meta.st_size, meta.st_mtime_ns, meta.st_ctime_ns)


@contextmanager
def opened(root, name, writable=False):
    flags = os.O_RDWR if writable else os.O_RDONLY
    fd = os.open(name, flags | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=root)
    with os.fdopen(fd, "r+b" if writable else "rb") as stream:
        before = os.fstat(fd)
        private(before)
        yield stream, before
        after = os.stat(name, dir_fd=root, follow_symlinks=False)
        private(after)
        require(signature(before) == signature(os.fstat(fd)) == signature(after))


def root_id(fd):
    with opened(fd, ".store-id") as (stream, meta):
        require(meta.st_size == 36)
        raw = stream.read(37)
        require(re.fullmatch(b"[a-f0-9-]{36}", raw))
        name = raw.decode("ascii")
        require(str(uuid.UUID(name)) == name)
        return name


def inventory(env, query):
    # Do not return object contents, user IDs or job IDs to the controller.
    # All available bytes must match their immutable publication. A deletion
    # may leave bytes pinned for retention, but must never be treated as live.
    meta = json.loads(query(env, """
      SELECT json_build_object(
        'roots',coalesce((SELECT json_agg(root_id ORDER BY root_id) FROM public.artifact_capacity),'[]'),
        'active', (SELECT count(*) FROM public.artifacts WHERE state='available' AND NOT starts_with(root_id,'s3-')),
        'versioned', coalesce((SELECT json_object_agg(id,n) FROM (
            SELECT c.root_id id, count(a.artifact_id) n FROM public.artifact_capacity c
            LEFT JOIN public.artifacts a ON a.root_id=c.root_id AND a.state='available'
            WHERE starts_with(c.root_id,'s3-') GROUP BY c.root_id
        ) counts),'{}'::json),
        'unsafe', EXISTS(SELECT FROM public.artifact_transfers WHERE state IN ('writing','purging'))
            OR EXISTS(SELECT FROM public.artifacts a WHERE a.state='available' AND (
                EXISTS(SELECT FROM public.artifact_tombstones t WHERE t.artifact_id=a.artifact_id)
             OR EXISTS(SELECT FROM public.artifact_restore_suppressions s WHERE s.artifact_id=a.artifact_id
                         OR s.version_id=a.version_id))))"""))
    require(not meta['unsafe'])
    return meta


def remote_audit(env, configs, expected):
    require(len(configs)==len(expected))
    if not configs:
        return
    # The archived operator always uses its own API, never an executable
    # from the registration, PATH, or the environment.
    location = Path(__file__).resolve().parent
    api = location / 'bin/orange-user-api'
    if (not (location/'manifest.json').exists() and not api.exists()
            and location.parts[-2:] == ('distribution','personal')
            and (location.parent.parent/'services/control-plane/Cargo.toml').is_file()):
        api = location.parent.parent / 'target/debug/orange-user-api'
    require(api.is_file() and not api.is_symlink() and api.resolve(strict=True) == api
            and os.access(api, os.X_OK) and not api.stat().st_mode & 0o022)
    host=env['PGHOST']
    require(host in ('127.0.0.1','::1'))
    if host=='::1':
        host='[::1]'
    account = quote(env['PGUSER'],safe='') + ':' + quote(env['PGPASSWORD'],safe='')
    url = f"postgresql://{account}@{host}:{env['PGPORT']}/{env['PGDATABASE']}"
    verified = {}
    for config in configs:
        require(config.is_absolute() and config.resolve(strict=True)==config)
        private(config.lstat())
        result = subprocess.run([api,'--audit-personal-s3'],capture_output=True,timeout=620,
            env=dict(PATH=os.defpath,ORANGE_ENV='development',DATABASE_URL=url,
                     ORANGE_ARTIFACT_S3_CONFIG=str(config)))
        require(result.returncode==0 and len(result.stdout)<=512)
        report=json.loads(result.stdout)
        require(set(report)=={'root','verified'} and report['root'] not in verified
                and type(report['verified']) is int and report['verified']>=0)
        verified[report['root']]=report['verified']
    require(verified==expected)


@contextmanager
def audit(paths, query, source, versioned=()):
    with ExitStack() as stack:
        roots = {}
        for path in paths:
            require(path.is_absolute() and path.resolve(strict=True) == path)
            fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
            stack.callback(os.close, fd)
            directory = os.fstat(fd)
            private(directory, True)
            stream, lock = stack.enter_context(opened(fd, '.store-lock', True))
            fcntl.flock(stream, fcntl.LOCK_EX | fcntl.LOCK_NB)
            name = root_id(fd)
            require(name not in roots)
            roots[name] = fd, path, signature(directory), signature(lock)

        def verify(env):
            meta = inventory(env, query)
            require(sorted([*roots, *meta['versioned']]) == sorted(meta['roots']))
            remote_audit(env, versioned, meta['versioned'])
            count = 0
            after = ''
            while count < meta['active']:
                rows = json.loads(query(env, """
                    SELECT coalesce(json_agg(batch), '[]') FROM (
                        SELECT a.artifact_id AS cursor, a.root_id AS root, t.published_key AS key,
                               a.sha256 AS digest, a.size_bytes AS bytes
                          FROM public.artifacts a JOIN public.artifact_transfers t
                            ON t.transfer_id=a.published_transfer_id AND t.artifact_id=a.artifact_id
                         WHERE a.state='available' AND NOT starts_with(a.root_id,'s3-')
                           AND t.state='attached' AND NOT t.published_deleted
                           AND a.artifact_id COLLATE "C">:'after'
                         ORDER BY a.artifact_id COLLATE "C" LIMIT 128
                    ) batch""", after=after))
                require(rows)
                for row in rows:
                    after = row['cursor']
                    require(re.fullmatch('[a-f0-9-]{36}', after) and str(uuid.UUID(after)) == after)
                    key = row['key']
                    require(re.fullmatch('published-[0-9a-f-]{36}', key)
                            and str(uuid.UUID(key[10:])) == key[10:])
                    require(row['root'] in roots)
                    with opened(roots[row['root']][0], key) as (stream, meta_file):
                        require(row['bytes'] == meta_file.st_size and 0 <= row['bytes'] <= 104857600)
                        require(hashlib.file_digest(stream, 'sha256').hexdigest() == row['digest'])
                    count += 1
            require(count == meta['active'])
            for name, (fd, path, folder, lock) in roots.items():
                require(signature(path.lstat()) == folder == signature(os.fstat(fd)))
                require(path.resolve(strict=True) == path and root_id(fd) == name)
                require(signature(os.stat('.store-lock', dir_fd=fd, follow_symlinks=False)) == lock)

        verify(source)
        yield verify
