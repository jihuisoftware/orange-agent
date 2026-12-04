"""Prepare a private, locked Admin test checkout before creating expiring fixture sessions."""
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tarfile
import tempfile

@contextmanager
def checkout(repo,node,cache,installed):
    source=subprocess.check_output(["git","rev-parse","HEAD"],cwd=repo,text=True).strip()
    npm=node.parent/"npm"
    with tempfile.TemporaryDirectory(prefix="admin-capacity-client-") as raw:
        tree=Path(raw).resolve()
        with tempfile.TemporaryFile() as stream:
            subprocess.run(["git","archive","--format=tar",source],cwd=repo,stdout=stream,check=True);stream.seek(0)
            with tarfile.open(fileobj=stream) as archive:archive.extractall(tree,filter="data")
        app=tree/"apps/admin"
        if (app/"dist").exists() or (app/"node_modules").exists():raise ValueError("Committed source unexpectedly contains generated outputs")
        env=dict(os.environ,PATH=str(node.parent)+os.pathsep+os.environ["PATH"])
        subprocess.run([node,npm,"ci","--offline","--no-audit","--fund=false","--cache",cache.resolve(strict=True)],cwd=app,env=env,check=True)
        if installed is None:
            subprocess.run([node,npm,"run","build"],cwd=app,env=env,check=True)
            site=app/"dist"
        else:site=installed.resolve(strict=True)
        index=site/"index.html"
        if not index.is_file() or index.is_symlink():raise ValueError("Expected an actual compiled Admin site")
        print(json.dumps(dict(admin_fixture_commit=source,private_admin_driver=True,built_private_site=installed is None,
                              admin_index_sha256=hashlib.sha256(index.read_bytes()).hexdigest())),flush=True)
        yield tree,site
