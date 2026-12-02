"""A process-scoped macOS qualification. Listeners never capture other host or network interfaces."""
from contextlib import ExitStack,contextmanager
import errno
from pathlib import Path
import platform
import select
import socket
import subprocess
import sys
import tempfile


@contextmanager
def capture():
    if platform.system()!="Darwin":raise RuntimeError("This IP denial profile requires macOS")
    with ExitStack() as stack:
        directory=Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="orange-ip-capture-",dir="/private/tmp")))
        profile=directory/"unix-only.sb"
        profile.write_text('(version 1)\n(allow default)\n(deny network-outbound (remote ip "*:*"))\n')
        prefix=["/usr/bin/sandbox-exec","-f",str(profile)]
        listeners=[]
        for family,host in ((socket.AF_INET,"127.0.0.1"),(socket.AF_INET6,"::1")):
            listener=stack.enter_context(socket.socket(family,socket.SOCK_STREAM))
            listener.bind((host,0));listener.listen(2);listener.settimeout(5)
            port=listener.getsockname()[1]
            # Calibrate both endpoints. The unsandboxed control must really deliver bytes.
            with socket.create_connection((host,port),timeout=4) as client:client.sendall(b"orange-fixture")
            conn,_=listener.accept()
            with conn:
                conn.settimeout(4)
                with conn.makefile("rb") as received:
                    if received.read(64)!=b"orange-fixture":raise RuntimeError("Capture listener did not receive its control")
            code="import socket,sys; s=socket.socket(int(sys.argv[1]),socket.SOCK_STREAM);s.settimeout(4);print(s.connect_ex((sys.argv[2],int(sys.argv[3]))));s.close()"
            denied=subprocess.check_output([*prefix,sys.executable,"-I","-B","-c",code,str(int(family)),host,str(port)],text=True,timeout=10)
            if int(denied.strip()) not in (errno.EACCES,errno.EPERM):raise RuntimeError("OS did not deny the protected IP control")
            listeners.append(listener)
        proxy="http://127.0.0.1:"+str(listeners[0].getsockname()[1])
        yield prefix,{k:proxy for k in ("HTTP_PROXY","HTTPS_PROXY","ALL_PROXY","http_proxy","https_proxy","all_proxy")}
        if select.select(listeners,[],[],0)[0]:raise RuntimeError("Private IP capture received unexpected inference traffic")
        print("PASS real native CPU inference under inherited IP denial, positive IPv4/IPv6 capture controls and no inference traffic at the test listeners")
