"""Read-only verification of the original, local OpenDAL roots during handoff."""
from contextlib import contextmanager, ExitStack
import fcntl
import hashlib
import json
import os
import re
import stat
import uuid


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
        'active', (SELECT count(*) FROM public.artifacts WHERE state='available'),
        'unsafe', EXISTS(SELECT FROM public.artifact_transfers WHERE state IN ('writing','purging'))
            OR EXISTS(SELECT FROM public.artifacts a WHERE a.state='available' AND (
                EXISTS(SELECT FROM public.artifact_tombstones t WHERE t.artifact_id=a.artifact_id)
             OR EXISTS(SELECT FROM public.artifact_restore_suppressions s WHERE s.artifact_id=a.artifact_id
                         OR s.version_id=a.version_id))))"""))
    require(not meta['unsafe'])
    return meta


@contextmanager
def audit(paths, query, source):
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
            # A versioned remote store has a different ID format and needs
            # provider-specific evidence. Never silently omit a registered root.
            require(sorted(roots) == meta['roots'])
            count = 0
            after = ''
            while count < meta['active']:
                rows = json.loads(query(env, """
                    SELECT coalesce(json_agg(batch), '[]') FROM (
                        SELECT a.artifact_id AS cursor, a.root_id AS root, t.published_key AS key,
                               a.sha256 AS digest, a.size_bytes AS bytes
                          FROM public.artifacts a JOIN public.artifact_transfers t
                            ON t.transfer_id=a.published_transfer_id AND t.artifact_id=a.artifact_id
                         WHERE a.state='available' AND t.state='attached' AND NOT t.published_deleted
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
