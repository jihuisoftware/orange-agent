#!/usr/bin/env python3.12
"""Activate an approved local control-plane release after digest, platform and database migration checks."""
import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import platform
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile

TARGETS={("Darwin","arm64"):"aarch64-apple-darwin",("Linux","aarch64"):"aarch64-unknown-linux-gnu"}


def require(ok,message):
    if not ok:raise ValueError(message)


def digest(file):
    with file.open("rb") as stream:return hashlib.file_digest(stream,"sha256").hexdigest()


def sync_dir(path):
    fd=os.open(path,os.O_RDONLY|os.O_DIRECTORY|os.O_NOFOLLOW)
    try:os.fsync(fd)
    finally:os.close(fd)


def private_dir(path):
    info=path.lstat()
    require(stat.S_ISDIR(info.st_mode) and info.st_uid==os.geteuid() and not info.st_mode&0o077,"private deployment directory required")


def credential(path):
    with os.fdopen(os.open(path,os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK),"rb") as stream:
        info=os.fstat(stream.fileno())
        require(stat.S_ISREG(info.st_mode) and info.st_uid==os.geteuid() and info.st_nlink==1 and not info.st_mode&0o077,"private database URL file required")
        data=stream.read(16385)
        require(0<len(data)<=16384,"invalid database URL file")
        return data.decode().strip()


def extracted(archive,expected,stage):
    # Hash and consume the same private copy. No code from the candidate runs before verification.
    with tempfile.TemporaryFile(dir=stage) as snapshot,os.fdopen(os.open(archive,os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK),"rb") as src:
        require(stat.S_ISREG(os.fstat(src.fileno()).st_mode),"regular release archive required")
        copied=hashlib.sha256()
        for chunk in iter(lambda:src.read(1024**2),b""):
            copied.update(chunk);snapshot.write(chunk)
        require(copied.hexdigest()==expected,"archive digest mismatch")
        snapshot.seek(0)
        seen=set(); modes={}
        with tarfile.open(fileobj=snapshot,mode="r:gz") as tar:
            for member in tar:
                path=PurePosixPath(member.name)
                require(member.isreg() and len(path.parts)>1 and path.parts[0]=="orange-platform"
                        and ".." not in path.parts and path.as_posix()==member.name and member.name not in seen,"unexpected release member")
                seen.add(member.name)
                dest=stage.joinpath(*path.parts[1:]);dest.parent.mkdir(parents=True,exist_ok=True)
                with dest.open("xb") as out,tar.extractfile(member) as data:
                    shutil.copyfileobj(data,out,1024**2)
                    mode=0o755 if member.mode&0o111 else 0o644
                    modes[dest.relative_to(stage).as_posix()]=mode
                    os.fchmod(out.fileno(),mode)
                    out.flush();os.fsync(out.fileno())
    return json.loads((stage/"manifest.json").read_bytes()),modes


def validate(tree,manifest,manifest_hash,modes):
    expected=set(manifest["sha256"])|{"manifest.json"}
    actual=set()
    for entry in tree.rglob("*"):
        info=entry.lstat()
        require(info.st_uid==os.geteuid() and not info.st_mode&0o022,"untrusted installed permissions")
        if stat.S_ISDIR(info.st_mode):continue
        name=entry.relative_to(tree).as_posix()
        require(stat.S_ISREG(info.st_mode) and info.st_nlink==1 and name in expected,"unexpected installed member")
        want=manifest_hash if name=="manifest.json" else manifest["sha256"][name]
        require(digest(entry)==want,"installed content differs")
        require(stat.S_IMODE(info.st_mode)==modes[name],"installed file mode differs")
        actual.add(name)
    require(actual==expected,"missing installed member")


def activate(args):
    require(re.fullmatch("[0-9a-f]{64}",args.sha256) and re.fullmatch("[0-9a-f]{40}",args.source),"invalid release identity")
    require(args.previous is None or re.fullmatch("[0-9a-f]{64}",args.previous),"invalid previous release")
    prefix=args.directory.absolute()
    private_dir(prefix)
    lock=os.open(prefix/".activation.lock",os.O_RDWR|os.O_CREAT|os.O_NOFOLLOW|os.O_NONBLOCK,0o600)
    with os.fdopen(lock,"rb+") as guard:
        info=os.fstat(lock)
        require(stat.S_ISREG(info.st_mode) and info.st_nlink==1 and info.st_uid==os.geteuid() and not info.st_mode&0o077,"invalid deployment lock")
        fcntl.flock(lock,fcntl.LOCK_EX)
        releases=prefix/"releases";releases.mkdir(mode=0o700,exist_ok=True);private_dir(releases)
        dest=releases/args.sha256;pointer=prefix/"current"
        previous=None
        if os.path.lexists(pointer):
            require(pointer.is_symlink(),"unexpected current entry")
            link=os.readlink(pointer)
            require(re.fullmatch("releases/[0-9a-f]{64}",link),"unknown current release")
            previous=link.split("/")[1];private_dir(releases/previous)
        require(previous==args.sha256 or previous==args.previous,"current release changed")
        with tempfile.TemporaryDirectory(dir=releases,prefix=".incoming-") as tmp:
            stage=Path(tmp)/"candidate";stage.mkdir(mode=0o700)
            manifest,modes=extracted(args.archive,args.sha256,stage)
            require(manifest.get("packaging_source",manifest.get("source"))==args.source and manifest.get("target")==TARGETS.get((platform.system(),platform.machine()))
                    and manifest.get("target") is not None,"incompatible release source or target")
            mh=digest(stage/"manifest.json");validate(stage,manifest,mh,modes)
            if os.path.lexists(dest):private_dir(dest);validate(dest,manifest,mh,modes)
            else:
                for directory,_,_ in os.walk(stage,topdown=False):sync_dir(directory)
                stage.rename(dest);sync_dir(releases)
            subprocess.run([sys.executable,"-I",dest/"verify.py"],cwd=dest,check=True,stdout=subprocess.DEVNULL)
            subprocess.run([dest/"bin/orange-user-api","--migrate-development"],env={"PATH":os.defpath,"ORANGE_ENV":"development",
                           "DATABASE_URL":credential(args.database_url_file)},cwd=dest,check=True,stdout=subprocess.DEVNULL)
            if previous!=args.sha256:
                new=Path(tmp)/"current"
                new.symlink_to("releases/"+args.sha256);new.replace(pointer);sync_dir(prefix)
        print(json.dumps({"source":args.source,"archive_sha256":args.sha256,"previous":previous,"changed":previous!=args.sha256,"migration_verified":True}))


if __name__=="__main__":
    os.umask(0o077)
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--archive",type=Path,required=True)
    cli.add_argument("--source",required=True)
    cli.add_argument("--sha256",required=True)
    cli.add_argument("--directory",type=Path,required=True)
    cli.add_argument("--database-url-file",type=Path,required=True)
    cli.add_argument("--previous")
    try:activate(cli.parse_args())
    except (ValueError,OSError,KeyError,tarfile.TarError,subprocess.SubprocessError) as error:
        sys.exit(str(error) if type(error) is ValueError and error.args and error.args[0] in
                 ("archive digest mismatch","current release changed","installed content differs","incompatible release source or target") else "Development release activation failed.")
