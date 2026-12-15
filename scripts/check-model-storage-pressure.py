"""Verify macOS cache I/O failure, same-artifact retry and the Flutter recovery messages."""
import os
from pathlib import Path
import platform
import plistlib
import shutil
import subprocess
import tempfile

from environment import APP, ROOT, tool_environment


def mount_for(image, mount):
    disks = plistlib.loads(subprocess.check_output(["hdiutil", "info", "-plist"]))["images"]
    for disk in disks:
        path = disk.get("image-path")
        if not isinstance(path, str) or Path(path).resolve() != image:
            continue
        for part in disk.get("system-entities", []):
            if part.get("mount-point") and Path(part["mount-point"]).resolve() == mount:
                return part["dev-entry"]
    return None


def main():
    if (platform.system(), platform.machine()) != ("Darwin", "arm64"):
        raise SystemExit("A macOS arm64 host is required for the mounted-volume acceptance")
    env, tools = tool_environment()
    env.setdefault("CARGO_TARGET_DIR", str(ROOT/".local/acceptance-targets/cache-volume"))
    env.setdefault("CARGO_PROFILE_DEV_DEBUG", "0")
    env.setdefault("CARGO_INCREMENTAL", "0")
    command = [tools["cargo"], "test", "--locked", "--offline", "-p", "orange-desktop-bridge",
               "--features", "cache-volume-tests", "--lib"]
    subprocess.run([*command, "--no-run"], cwd=ROOT, env=env, check=True)
    folder = Path(tempfile.mkdtemp(prefix="orange-cache-volume-", dir="/private/tmp")).resolve()
    mount = folder/"volume"
    image = folder/"scratch.dmg"
    mount.mkdir(mode=0o700)
    try:
        subprocess.run(["hdiutil","create","-size","24m","-fs","HFS+","-volname","OrangeCacheTest","-layout","NONE",image],check=True)
        subprocess.run(["hdiutil","attach","-nobrowse","-owners","on","-mountpoint",mount,image],check=True)
        if mount_for(image,mount) is None or mount.stat().st_dev == folder.stat().st_dev:
            raise RuntimeError("The owned disk image is not mounted at the fixture path")
        stats = os.statvfs(mount)
        free = stats.f_bavail * stats.f_frsize
        if stats.f_blocks * stats.f_frsize > 32 * 1024**2 or free < 4 * 1024**2:
            raise RuntimeError("Unexpected scratch volume capacity")
        result = subprocess.run([*command,"service::storage_pressure::","--","--nocapture"],cwd=ROOT,
            env=dict(env,ORANGE_TEST_CACHE_VOLUME=str(mount),ORANGE_TEST_CACHE_FILL_BYTES=str(free-256*1024)),
            stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,timeout=120)
        print(result.stdout,end="",flush=True)
        if result.returncode or "2 passed; 0 failed" not in result.stdout or "PASS preflight denied writes" not in result.stdout or "PASS real ENOSPC refused model activation" not in result.stdout:
            raise RuntimeError("Missing native pressure and error-code evidence")
    finally:
        device = mount_for(image,mount) if image.exists() else None
        if device:
            subprocess.run(["hdiutil","detach",device],check=True,timeout=45)
        if mount.stat().st_dev != folder.stat().st_dev:
            raise RuntimeError("Scratch volume still mounted; retained fixture directory")
        shutil.rmtree(folder)
    flutter = [tools["flutter"],"--suppress-analytics","--no-version-check"]
    subprocess.run([*flutter,"pub","get","--offline","--enforce-lockfile"],cwd=APP,env=env,check=True)
    subprocess.run([*flutter,"test","--no-pub","test/model_exit_state_test.dart"],cwd=APP,env=env,check=True)
    print("PASS actual macOS storage pressure, kept cache quota semantics and Flutter recovery messages")


if __name__=="__main__":
    main()
