#!/usr/bin/env python3.12
"""Rehearse only the two pinned macOS development packages in disposable private slots."""
import argparse
import hashlib
import json
import multiprocessing
import os
from pathlib import Path
import platform
import plistlib
import stat
import sys
import secrets
import subprocess
import tarfile
import tempfile

from environment import ROOT
from model_bundle import digest, verify_embedded

LOCK_SHA256 = "b83afd380fcc06ea5f0617e89b237f7fd1325bbc57daacfd4f692196ae743748"
# The spawned interruption probe reads the same argv as its parent.
V02_DATA = "--v02-data" in sys.argv[1:]
V03_DATA = "--v03-data" in sys.argv[1:]
V03_SHA256 = "748a0fb0160c967394c2c4d93ec67b3186f2a2ebcfda4a87f85a5b7160982469"
OFFLINE_DATA = V03_DATA or V02_DATA or "--offline-data" in sys.argv[1:]
V02_SHA256 = "6e3c069f1db4c7ade8cf99460f120658c0bc4dd4afea4d53bd0454b8f59c2370"
OFFLINE_LOCK_SHA256 = "7e4f261c1167dbb55ab42a140673f5193998b0f1a343f2d0abc7aff00f4370a3"
APP = "orange_desktop.app"


class Refused(ValueError):
    pass


def require(ok, reason):
    if not ok:
        raise Refused(reason)


def unique(items):
    obj = dict(items)
    require(len(obj) == len(items), "duplicate metadata field")
    return obj


def profile():
    lock = "offline-rehearsal.lock.json" if OFFLINE_DATA else "desktop-rehearsal.lock.json"
    if V02_DATA:
        lock = "personal-v02-rehearsal.lock.json"
    if V03_DATA:
        lock = "personal-v03-rehearsal.lock.json"
    raw = (ROOT / "config" / lock).read_bytes()
    require(hashlib.sha256(raw).hexdigest() == (V03_SHA256 if V03_DATA else V02_SHA256 if V02_DATA else OFFLINE_LOCK_SHA256 if OFFLINE_DATA else LOCK_SHA256), "unknown local release profile")
    config = json.loads(raw, object_pairs_hook=unique)
    require(config["format"] == 1 and config["scope"] == "local-macos-arm64-rehearsal", "profile scope")
    releases = config["releases"]
    labels = ["build-6", "build-7"] if OFFLINE_DATA else ["checkout", "wallet"]
    if V02_DATA:
        labels = ["build-7", "build-8"]
    if V03_DATA:
        labels = ["build-8","build-9"]
    require([r["label"] for r in releases] == labels, "unexpected release direction")
    pins = {r["archive_sha256"]: r for r in releases}
    require(len(pins) == 2, "duplicate slot")
    return pins


PINS = profile()
PREVIOUS, CANDIDATE = PINS


def private_root(root):
    st = root.lstat()
    require(root.resolve(strict=True) == root and stat.S_ISDIR(st.st_mode) and st.st_uid == os.geteuid()
            and not st.st_mode & 0o077, "private canonical staging directory required")


def tree_digest(app):
    # Bind every file, executable bit and internal link to its slot.
    entries = {}
    for p in [app, *app.rglob("*")]:
        key = p.relative_to(app.parent).as_posix()
        st = p.lstat()
        if stat.S_ISLNK(st.st_mode):
            link = os.readlink(p)
            require(not os.path.isabs(link) and p.resolve(strict=True).is_relative_to(app), "external link")
            entries[key] = ["link", link]
        elif stat.S_ISREG(st.st_mode):
            require(st.st_nlink == 1, "linked app file")
            entries[key] = ["file", bool(st.st_mode & 0o111), digest(p)]
        elif stat.S_ISDIR(st.st_mode):
            entries[key] = ["dir"]
        else:
            raise Refused("irregular entry")
    return hashlib.sha256(json.dumps(entries, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def stage(source, release, root):
    private_root(root)
    require(release in PINS, "unknown archive")
    entry = PINS[release]
    st = source.lstat()
    require(stat.S_ISREG(st.st_mode), "archive must be a regular file")
    destination = root / release
    # Only unpack the exact checked bytes. No trusting a path re-opened after hashing.
    with tempfile.TemporaryFile(dir=root) as fixed, source.open("rb") as inp:
        data = inp.read(entry["bytes"] + 1)
        require(len(data) == entry["bytes"] and hashlib.sha256(data).hexdigest() == release, "archive mismatch")
        fixed.write(data)
        fixed.seek(0)
        destination.mkdir(mode=0o700)
        with tarfile.open(fileobj=fixed, mode="r:gz") as bundle:
            bundle.extractall(destination, filter="data")
    require(tree_digest(destination / APP) == entry["tree_sha256"], "staging mismatch")
    return destination / APP


def probe(root, release):
    private_root(root)
    require(release in PINS, "unknown activation")
    slot = root / release
    private_root(slot)
    app = slot / APP
    require(app.resolve(strict=True) == app, "redirected application")
    entry = PINS[release]
    expected = entry["verification"]
    require(tree_digest(app) == entry["tree_sha256"], "slot content differs from approved release")
    verify_signature(app)
    contents = app / "Contents"
    info = plistlib.loads((contents / "Info.plist").read_bytes())
    require(info["CFBundleIdentifier"] == expected["app_bundle_id"] == "dev.orangeagent.orangeDesktop"
            and info["CFBundleShortVersionString"] == expected["version"]
            and info["LSMinimumSystemVersion"] == expected["app_minimum_macos"], "bundle identity mismatch")
    ent = plistlib.loads(subprocess.check_output(["codesign", "-d", "--entitlements", ":-", app], stderr=subprocess.DEVNULL))
    required = ["com.apple.security.app-sandbox", "com.apple.security.network.client",
                "com.apple.security.files.user-selected.read-write"]
    require(all(ent.get(k) is True for k in required) and not ent.get("com.apple.security.get-task-allow"), "sandbox mismatch")
    manifest = json.loads((contents / "Resources/orange-model-embed.json").read_bytes(), object_pairs_hook=unique)
    endpoint = json.loads((ROOT / "config/personal-account-origin.json").read_bytes())["user_api_origin"]
    require(manifest["configuration"] == "Release" and manifest["personal_api_origin"] == endpoint
            and manifest["personal_worker"] == expected["worker_pin"], "service binding mismatch")
    model = verify_embedded(contents, require_current=False)
    require(model["runtime_commit"] == expected["runtime_commit"]
            and model["minimum_macos"] == expected["model_backend_minimum_macos"], "runtime mismatch")
    executable = contents / "MacOS/orange_desktop"
    require(info["CFBundleExecutable"] == executable.name and executable.resolve(strict=True) == executable, "wrong entry point")
    require(subprocess.check_output(["xcrun", "lipo", "-archs", executable], text=True).split()
            == expected["architectures"] == ["arm64"], "wrong architecture")
    require(not any(app.rglob("*.gguf")), "unexpected weights")
    current = tuple(map(int, platform.mac_ver()[0].split(".")))
    for key in ("app_minimum_macos", "model_backend_minimum_macos"):
        require(current >= tuple(map(int, expected[key].split("."))), "incompatible OS")
    actual = json.loads(subprocess.check_output([executable, "--verify-installation"], timeout=35), object_pairs_hook=unique)
    require(actual == expected["bridge_probe"], "unexpected bridge ABI")
    if OFFLINE_DATA:
        update = json.loads(subprocess.check_output(
            [executable, "--verify-update"], timeout=35), object_pairs_hook=unique)
        require(update["build"] == info["CFBundleVersion"] == expected["update_probe"]["build"]
                and update["identity"] == expected["update_probe"]["identity"]
                and update["channel"] == "unconfigured" and update["signature"] == "local",
                "wrong offline release identity")
    return actual


def verify_signature(app):
    subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True,
                   stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, timeout=35)


def validate_state(state):
    require(type(state) is dict and set(state) == {"current", "fallback", "pending"}, "unknown journal fields")
    require(type(state["pending"]) is bool and all(type(state[k]) is str and state[k] in PINS for k in ("current", "fallback")),
            "invalid slot state")
    if state["pending"]:
        require(state["fallback"] == PREVIOUS and state["current"] == CANDIDATE, "invalid pending direction")
    else:
        require(state["fallback"] == PREVIOUS, "invalid fallback")
    return state


def read(root):
    private_root(root)
    path = root / "slots.json"
    st = path.lstat()
    require(stat.S_ISREG(st.st_mode) and st.st_nlink == 1 and st.st_size < 512, "invalid slot journal")
    return validate_state(json.loads(path.read_bytes(), object_pairs_hook=unique))


def store(root, current, pending=False):
    private_root(root)
    state = validate_state(dict(current=current, fallback=PREVIOUS, pending=pending))
    with tempfile.NamedTemporaryFile("w", dir=root, delete=False) as f:
        json.dump(state, f, sort_keys=True)
        f.flush()
        os.fsync(f.fileno())
    os.replace(f.name, root / "slots.json")
    descriptor = os.open(root, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(descriptor)
    finally:
        os.close(descriptor)


def recover(root):
    state = read(root)
    slot = state["fallback"] if state["pending"] else state["current"]
    probe(root, slot)
    if state["pending"]:
        store(root, slot)
    return slot


def prepare(root):
    require(recover(root) == PREVIOUS, "current slot mismatch")
    probe(root, CANDIDATE)
    store(root, CANDIDATE, True)


def commit(root):
    require(read(root)["pending"], "no verified pending slot")
    probe(root, CANDIDATE)
    store(root, CANDIDATE)


def rollback(root):
    state = read(root)
    require(state["current"] == CANDIDATE and not state["pending"], "no committed upgrade")
    probe(root, PREVIOUS)
    store(root, PREVIOUS)


def interrupt(root):
    prepare(root)
    os._exit(75)


def rejected(call, reason):
    try:
        call()
    except Refused as e:
        require(str(e) == reason, "unexpected rejection")
    else:
        raise AssertionError("not rejected: " + reason)


def check_data(root, phase):
    """Exercise a separate host process against a shared, test-owned data directory."""
    from environment import APP as source, tool_environment
    bundle = recover(root)
    require(bundle == (PREVIOUS if phase in ("seed", "rollback") else CANDIDATE), "wrong probe slot")
    bridge = root / bundle / APP / "Contents/Frameworks/orange_desktop_bridge.framework/Versions/A/orange_desktop_bridge"
    require(bridge.resolve(strict=True) == bridge and bridge.is_file(), "unexpected framework path")
    if phase == "seed":
        (root / "data").mkdir(mode=0o700)
        (root / "work").mkdir(mode=0o700)
        (root / "nonce").write_text(secrets.token_hex(16))
    env, tools = tool_environment()
    env = {k: v for k, v in env.items() if not k.startswith(("ORANGE_", "PG")) and k != "DATABASE_URL"}
    env.update(ORANGE_REHEARSAL_PHASE=phase, ORANGE_REHEARSAL_ROOT=str(root),
               ORANGE_REHEARSAL_NONCE=(root / "nonce").read_text(),
               ORANGE_REHEARSAL_BRIDGE=str(bridge), CARGO_NET_OFFLINE="true")
    if V02_DATA or V03_DATA:
        # Load each installed framework with the FRB client from its own source.
        revision = PINS[bundle]["source"]
        driver = root / ("driver-" + revision)
        source = driver / "apps/desktop"
        if not driver.exists():
            driver.mkdir(mode=0o700)
            inputs = ["apps/desktop/" + name for name in (
                "pubspec.yaml","pubspec.lock","lib/src/rust",
                "integration_test/reopen_host.dart")]
            with tempfile.TemporaryFile() as tar:
                subprocess.run(["git","archive","--format=tar",revision,"--",*inputs],
                               stdout=tar,cwd=ROOT,check=True)
                tar.seek(0)
                with tarfile.open(fileobj=tar) as checkout:
                    require(all(m.isdir() or m.isfile() for m in checkout),"invalid test driver")
                    checkout.extractall(driver,filter="data")
            # This common test was written after build 7. Keep the same
            # assertions in all four phases, importing only slot-local APIs.
            (source / "acceptance").mkdir()
            (source / "acceptance/offline_upgrade_test.dart").write_bytes(subprocess.check_output(
                ["git","show",PINS[CANDIDATE]["source"]+":apps/desktop/acceptance/offline_upgrade_test.dart"],cwd=ROOT))
            subprocess.run([tools["flutter"],"--suppress-analytics","--no-version-check",
                            "pub","get","--offline","--enforce-lockfile"],
                           cwd=source,check=True,timeout=90,env=env)
    run = subprocess.run([tools["flutter"], "--suppress-analytics", "--no-version-check", "test",
                          "--no-pub", "--reporter", "expanded", "acceptance/offline_upgrade_test.dart"],
                         text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, cwd=source,
                         timeout=600, env=env)
    print(run.stdout, flush=True)
    run.check_returncode()
    require("OFFLINE_SLOT " + phase + " " in run.stdout and "All tests passed!" in run.stdout,
            "missing cross-release data probe")


def main():
    if not __debug__ or platform.system() != "Darwin" or platform.machine() != "arm64":
        raise RuntimeError("Use the qualified macOS arm64 test machine with assertions enabled")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("previous", type=Path)
    parser.add_argument("candidate", type=Path)
    parser.add_argument("--offline-data", action="store_true",
                        help="Use build 6 and 7 pins and check data across both installed frameworks")
    parser.add_argument("--v02-data", action="store_true",
                        help="Check build 7 and 8 with their respective pinned native bindings")
    parser.add_argument("--v03-data", action="store_true",
                        help="Check build 8 and 9 with their respective pinned native bindings")
    args = parser.parse_args()
    require(sum((args.v02_data,args.v03_data,args.offline_data))<=1, "ambiguous release selection")
    require((args.v03_data or args.v02_data or args.offline_data) == OFFLINE_DATA and args.v02_data==V02_DATA and args.v03_data==V03_DATA, "unexpected release selection")
    with tempfile.TemporaryDirectory(prefix="oa-v01-" if OFFLINE_DATA else "oa-slot-", dir="/private/tmp") as tmp:
        root = Path(tmp).resolve()
        before = stage(args.previous, PREVIOUS, root)
        rejected(lambda: stage(args.previous, CANDIDATE, root), "archive mismatch")
        after = stage(args.candidate, CANDIDATE, root)
        old_abi = probe(root, PREVIOUS)
        store(root, PREVIOUS)
        if OFFLINE_DATA:
            check_data(root, "seed")
        child = multiprocessing.get_context("spawn").Process(target=interrupt, args=(root,))
        child.start()
        child.join(timeout=100)
        if child.is_alive():
            child.terminate()
            child.join()
            raise TimeoutError("activation probe timed out")
        require(child.exitcode == 75 and read(root)["pending"], "no interruption observed")
        require(recover(root) == PREVIOUS and not read(root)["pending"], "interrupted activation recovery failed")
        prepare(root)
        commit(root)
        require(recover(root) == CANDIDATE, "unexpected current release")
        new_abi = probe(root, CANDIDATE)
        if OFFLINE_DATA:
            check_data(root, "upgrade")
        # Both have valid local signatures. Swapping two valid
        # apps must still be refused by their independent inventory bindings.
        moved = root / "exchange.app"
        before.rename(moved)
        after.rename(before)
        moved.rename(after)
        for slot in (PREVIOUS, CANDIDATE):
            rejected(lambda: probe(root, slot), "slot content differs from approved release")
        rejected(lambda: rollback(root), "slot content differs from approved release")
        require(read(root)["current"] == CANDIDATE, "invalid fallback was activated")
        after.rename(moved)
        before.rename(after)
        moved.rename(before)
        rollback(root)
        require(recover(root) == PREVIOUS, "rollback failed")
        if OFFLINE_DATA:
            check_data(root, "rollback")
            prepare(root)
            commit(root)
            check_data(root, "return")
            rollback(root)
        prepare(root)
        marker = after / "Contents/Resources/orange-model-embed.json"
        with marker.open("ab") as f:
            f.write(b" ")
        try:
            verify_signature(after)
        except subprocess.CalledProcessError as exc:
            require(exc.returncode != 0, "modified signature not rejected")
        else:
            raise AssertionError("unexpected valid modified signature")
        rejected(lambda: commit(root), "slot content differs from approved release")
        require(recover(root) == PREVIOUS, "unverified slot committed")
        journal = root / "slots.json"
        saved = journal.read_bytes()
        journal.write_bytes(b'{"current":"x",'+saved[1:])
        rejected(lambda: recover(root), "duplicate metadata field")
        journal.write_bytes(saved)
        require(recover(root) == PREVIOUS, "final slot mismatch")
        print(json.dumps(dict(previous=PREVIOUS, candidate=CANDIDATE, old_probe=old_abi, new_probe=new_abi,
                    interrupted_exit=child.exitcode, recovered=True, upgrade=True, rollback=True,
                    offline_data_verified=OFFLINE_DATA, modified_signature_rejected=True, swapped_apps_rejected=True, bad_fallback_rejected=True,
                    wrong_archive_rejected=True, duplicate_fields_rejected=True, system_install=False, public_signing=False)))


if __name__ == "__main__":
    main()
