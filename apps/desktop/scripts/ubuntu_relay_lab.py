"""Private fault-injection gateway for the Ubuntu personal relay acceptance.

Run by check-ubuntu-relay.py over an existing, verified SSH control connection.
Only the caller leg is shaped. The local node sees the real relay directly.
No arbitrary forwarding target, external listener, routing or firewall change.
"""
import asyncio
import hashlib
import json
import os
from pathlib import Path
import re
import select
import signal
import sqlite3
import subprocess
import sys
import tempfile
import time
from urllib.parse import urlsplit


def emit(value):
    print(json.dumps(value), flush=True)


class CallerLink:
    def __init__(self, port, delay_ms):
        if not 1024 <= port <= 65535 or not 0 <= delay_ms <= 250:
            raise ValueError('Invalid fixture port or delay')
        self.port = port
        self.delay_ms = delay_ms
        self.up = True
        self.sessions = set()
        self.connected = self.rejected = self.dropped = 0
        self.recovered = self.forwarded = 0
        self.cut_at = self.outage_ms = None

    async def pump(self, reader, writer):
        while chunk := await reader.read(65536):
            await asyncio.sleep(self.delay_ms / 1000)
            writer.write(chunk)
            await writer.drain()
            self.forwarded += len(chunk)

    async def accept(self, reader, writer):
        if not self.up or len(self.sessions) >= 8:
            self.rejected += 1
            writer.close()
            return
        task = asyncio.current_task()
        self.sessions.add(task)
        pipes = []
        upstream = None
        try:
            async with asyncio.timeout(3):
                back, upstream = await asyncio.open_connection('127.0.0.1', self.port)
            self.connected += 1
            if self.outage_ms is not None:
                self.recovered += 1
            pipes = [asyncio.create_task(self.pump(reader, upstream)),
                     asyncio.create_task(self.pump(back, writer))]
            done, _ = await asyncio.wait(pipes, return_when=asyncio.FIRST_COMPLETED)
            for finished in done:
                finished.result()
        except (ConnectionError, TimeoutError):
            pass
        finally:
            for pipe in pipes:
                pipe.cancel()
            writer.close()
            if upstream is not None:
                upstream.close()
            await asyncio.gather(*pipes, return_exceptions=True)
            self.sessions.discard(task)

    async def drop_all(self):
        self.up = False
        active = tuple(self.sessions)
        for task in active:
            task.cancel()
        await asyncio.gather(*active, return_exceptions=True)
        return len(active)

    async def cut(self):
        if self.cut_at is not None or not self.forwarded:
            raise RuntimeError('Expected a live caller connection')
        self.cut_at = time.monotonic()
        self.dropped = await self.drop_all()
        if not self.dropped:
            raise RuntimeError('No active caller connection was interrupted')

    def restore(self):
        if not self.rejected or self.cut_at is None or self.up:
            raise RuntimeError('Missing actual offline attempt')
        self.outage_ms = round((time.monotonic() - self.cut_at) * 1000)
        self.up = True

    def summary(self):
        return dict(delay_each_way_ms=self.delay_ms, interrupted=self.dropped,
                    rejected=self.rejected, reconnected=self.recovered,
                    outage_ms=self.outage_ms, forwarded_bytes=self.forwarded)


async def expect(reader, command):
    async with asyncio.timeout(210):
        if await reader.readline() != (command + '\n').encode():
            raise RuntimeError('Unexpected or closed lab control channel')


async def exercise(port, delay_ms, approval):
    link = CallerLink(port, delay_ms)
    control = asyncio.StreamReader(limit=1024)
    transport, _ = await asyncio.get_running_loop().connect_read_pipe(
        lambda: asyncio.StreamReaderProtocol(control), sys.stdin.buffer)
    try:
        async with await asyncio.start_server(link.accept, '127.0.0.1', 0) as gateway:
            # One reply per request: the SSH pipe may coalesce adjacent lines
            # into a single buffered read before the driver polls its fd.
            emit({'approval': approval, 'ingress': gateway.sockets[0].getsockname()[1]})
            await expect(control, 'cut')
            await link.cut()
            emit('blocked')
            await expect(control, 'restore')
            link.restore()
            emit('restored')
            await expect(control, 'finish')
            if not link.recovered:
                raise RuntimeError('No new connection after restoration')
            return link.summary()
    finally:
        await link.drop_all()
        transport.close()


def run(state, size, digest, delay_ms, mode):
    if mode not in ('relay', 'adaptive'):
        raise ValueError('Unsupported lab transport')
    if not 0 < size <= 128*1024*1024 or not re.fullmatch('[0-9a-f]{64}', digest):
        raise ValueError('Expected pinned Linux coordinator')
    emit('ready-for-coordinator')
    data = sys.stdin.buffer.read(size)
    if len(data) != size or not data.startswith(b'\x7fELF') or hashlib.sha256(data).hexdigest() != digest:
        raise ValueError('Bad coordinator artifact')
    exe = state / 'coordinator'
    exe.write_bytes(data)
    exe.chmod(0o700)
    del data

    def cli(*args):
        return subprocess.check_output([exe, args[0], state, *args[1:]], timeout=10)

    cli('keygen')
    emit('ready-for-pending')
    request = sys.stdin.buffer.readline(8192)
    status = json.loads(request)
    pending = state / 'pending.json'
    pending.write_bytes(request)
    binding = state / 'binding.json'
    binding.write_bytes(cli('propose', status['registration']['caller'], status['node']))
    pair = json.loads(binding.read_bytes())
    with subprocess.Popen([exe, 'managed', state, binding, '360'],
                          stdout=subprocess.PIPE, stdin=subprocess.DEVNULL) as child:
        try:
            if not select.select([child.stdout], [], [], 25)[0]:
                raise TimeoutError('Coordinator failed to start')
            url = child.stdout.readline(1024).decode().strip()
            addr = urlsplit(url)
            if addr.scheme != 'http' or addr.hostname != '127.0.0.1' or not addr.port:
                raise ValueError('Expected private relay')
            # Both devices can exchange QUIC candidates, but their isolated
            # loopback interfaces cannot deliver peer UDP to the other host.
            candidates = ['--adaptive','127.0.0.1','127.0.0.1'] if mode=='adaptive' else []
            approval = json.loads(cli('offer', binding, pending, url, *candidates))
            result = asyncio.run(exercise(addr.port, delay_ms, approval))
            if child.wait(timeout=15) != 0:
                raise RuntimeError('Unexpected relay shutdown')
        finally:
            if child.poll() is None:
                child.send_signal(signal.SIGINT)
                try:
                    child.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait()
    with sqlite3.connect((state/'bindings.sqlite').as_uri()+'?mode=ro', uri=True) as db:
        row = db.execute('SELECT epoch,revoked,presence,live_until FROM bindings WHERE id=? AND caller=? AND node=?',
                         (pair['id'],pair['caller'],pair['node'])).fetchone()
        count = db.execute('SELECT count(*) FROM permits').fetchone()[0]
    if row != (pair['epoch']+1,1,None,0) or count:
        raise RuntimeError('Withdrawal not durable')
    emit(dict(result, revoked=True, permits=count, coordinator=digest, mode=mode))


if __name__ == '__main__':
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix='oa-lab-', dir='/tmp') as folder:
        run(Path(folder), int(sys.argv[1]), sys.argv[2], int(sys.argv[3]), sys.argv[4])
