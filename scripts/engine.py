#!/usr/bin/env python3.12
"""Build one opt-in engine without changing the Orange Cargo workspace or a running app."""
import argparse
import fcntl
import hashlib
import json
import mmap
import os
from pathlib import Path
import platform
import re
import shlex
import shutil
import subprocess
import sys
import tarfile
import tempfile
import tomllib

ROOT = Path(__file__).resolve().parents[1]
LOCK = ROOT / "engines/engines.lock"
CONFIG = ROOT / "engines/codex/engine.toml"
CACHE = ROOT / ".local/engines/codex"
OLD_CACHE = ROOT / "apps/desktop/.local/engines/codex"
SOURCE = CONFIG.parent / "source"
PATCHES = CONFIG.parent / "patches"
UPSTREAM = "https://github.com/openai/codex.git"
TARGET = "aarch64-apple-darwin"


def require(ok, message):
    if not ok:
        raise ValueError(message)


def digest(file):
    with file.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def check_private_paths(binary):
    # Keep the check streaming over mapped pages. A dev-small CLI can be
    # larger than a gigabyte and both sandboxed and standalone copies ship.
    with binary.open("rb") as source, mmap.mmap(source.fileno(),0,access=mmap.ACCESS_READ) as data:
        for prefix in (Path.home(),CACHE,OLD_CACHE,ROOT):
            require(data.find(os.fsencode(prefix)+b"/")==-1,
                    "Codex embeds a private path; rebuild from pinned sources")


def key(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True).encode()).hexdigest()


def atomic(file, value):
    with tempfile.NamedTemporaryFile(dir=file.parent, delete=False) as tmp:
        tmp.write((json.dumps(value, indent=2) + "\n").encode())
    os.replace(tmp.name, file)


def output(*cmd, **kwargs):
    return subprocess.check_output(cmd, text=True, **kwargs).strip()


def git(repo, *args):
    return ["git", "--git-dir", str(repo), *args]


def git_env(ssh):
    env = dict(os.environ, GIT_TERMINAL_PROMPT="0", GIT_CONFIG_NOSYSTEM="1",
               GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_COUNT="0")
    if ssh:
        env.update(GIT_CONFIG_COUNT="1", GIT_CONFIG_KEY_0="url.git@github.com:.insteadOf",
                   GIT_CONFIG_VALUE_0="https://github.com/",
                   GIT_SSH_COMMAND="ssh -oBatchMode=yes -oStrictHostKeyChecking=yes -oConnectTimeout=12 -oForwardAgent=no")
    return env


def repository(name, url, rev, args):
    require(re.fullmatch("[a-f0-9]{40}", rev), "A full Git commit is required")
    repo = CACHE / name
    env = git_env(args.ssh)
    if not repo.exists():
        require(not args.offline, "No local source cache")
        subprocess.run(["git", "init", "-q", "--bare", repo], check=True, env=env)
    if subprocess.run(git(repo, "cat-file", "-e", rev+"^{commit}"),
                      stderr=subprocess.DEVNULL, env=env).returncode:
        require(not args.offline, "Missing cached source " + rev)
        subprocess.run(git(repo, "fetch", "--depth=1", "--no-tags", url, rev+":refs/orange/"+rev),
                       env=env, check=True, timeout=240)
    require(output(*git(repo, "rev-parse", rev+"^{commit}")) == rev, "Source is not a commit")
    return repo


def unpack(repo, rev, path):
    # No checkout hooks, submodules, credentials, or untracked reference files.
    with tempfile.TemporaryFile(dir=CACHE) as buf:
        subprocess.run(git(repo, "archive", "--format=tar", rev), stdout=buf, check=True)
        buf.seek(0)
        with tarfile.open(fileobj=buf, mode="r:") as archive:
            archive.extractall(path, filter="data")


def release_lock(data, version):
    # Release commits bump workspace.package.version but the upstream lock
    # may still use 0.0.0 for workspace crates. Do not re-resolve any crates.
    packages = tomllib.loads(data.decode())["package"]
    count = sum(p["version"] == "0.0.0" and "source" not in p for p in packages)
    require(data.count(b'version = "0.0.0"') == count, "Unexpected placeholder outside workspace")
    return data.replace(b'version = "0.0.0"', f'version = "{version}"'.encode())


def source_pin(repo, rev):
    def read(name):
        return subprocess.check_output(git(repo, "show", rev+":codex-rs/"+name))
    version = tomllib.loads(read("Cargo.toml").decode())["workspace"]["package"]["version"]
    rust = tomllib.loads(read("rust-toolchain.toml").decode())["toolchain"]["channel"]
    require(re.fullmatch(r"\d+\.\d+\.\d+", rust), "Upstream Rust must be pinned")
    require(re.fullmatch(r"\d+\.\d+\.\d+", version) and version != "0.0.0",
            "Choose an upstream release commit")
    lock = read("Cargo.lock")
    return dict(version=version, commit=rev, tree=output(*git(repo, "rev-parse", rev+"^{tree}")),
                cargo_lock_sha256=hashlib.sha256(lock).hexdigest(), rust=rust,
                build_lock_sha256=hashlib.sha256(release_lock(lock, version)).hexdigest())


def materialize(repo, pin, dest):
    require(pin == source_pin(repo, pin["commit"]), "Codex source pin mismatch")
    unpack(repo, pin["commit"], dest)
    require(digest(dest/"codex-rs/Cargo.lock") == pin["cargo_lock_sha256"], "Cargo.lock mismatch")
    for name in ("LICENSE", "NOTICE"):
        require((dest/name).is_file(), "Missing upstream " + name)


def migrate_cache():
    """Move the old cache once, without copying the toolchain or merging caches."""
    if CACHE.exists() or not OLD_CACHE.is_dir():
        return
    require(not OLD_CACHE.is_symlink() and (OLD_CACHE/"upstream.git").is_dir(),
            "Unrecognized desktop engine cache")
    with (OLD_CACHE/".lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        CACHE.parent.mkdir(parents=True, exist_ok=True)
        require(not CACHE.exists(), "Engine cache already present")
        OLD_CACHE.rename(CACHE)
        # Cargo's local clones can store absolute paths to the bare repositories.
        for cfg in [CACHE/"v8.git/config", *(CACHE/"cargo/git/checkouts").glob("**/.git/config")]:
            if cfg.is_file() and not cfg.is_symlink():
                data = cfg.read_bytes()
                old = os.fsencode(OLD_CACHE/"cargo/git/db") + b"/"
                if old in data:
                    cfg.write_bytes(data.replace(old, os.fsencode(CACHE/"cargo/git/db") + b"/"))


def source_matches(repo, rev, path):
    """Compare every exported file, including executable bits, links and untracked edits."""
    if path.is_symlink() or not path.is_dir():
        return False
    entries = subprocess.check_output(git(repo, "ls-tree", "-rz", rev))
    expected = {}
    for row in entries.split(b"\0"):
        if row:
            info, name = row.split(b"\t", 1)
            mode, _, oid = info.split()
            expected[os.fsdecode(name)] = (mode, oid)
    for item in path.rglob("*"):
        if item.is_symlink():
            mode, data = b"120000", os.fsencode(os.readlink(item))
        elif item.is_dir():
            continue
        elif item.is_file():
            mode = b"100755" if item.stat().st_mode & 0o100 else b"100644"
            data = item.read_bytes()
        else:
            return False
        oid = hashlib.sha1(b"blob %d\0" % len(data) + data).hexdigest().encode()
        if expected.pop(str(item.relative_to(path)), None) != (mode, oid):
            return False
    return not expected


def publish_source(repo, pin, manifest=None):
    """Only replace a clean managed reference. A failed lock write restores the old tree."""
    rev = pin["commit"]
    marker = CACHE/"source.json"
    prior = json.loads(marker.read_bytes()) if marker.is_file() else {}
    present = SOURCE.exists() or SOURCE.is_symlink()
    if present:
        old = prior.get("commit", rev)
        require(re.fullmatch("[a-f0-9]{40}", old) and source_matches(repo, old, SOURCE),
                f"Local changes in {SOURCE}. Save them outside source/ before refreshing.")
        if old == rev:
            if manifest is not None:
                atomic(LOCK, dict(manifest, codex=pin))
            return
    with tempfile.TemporaryDirectory(dir=CACHE) as tmp:
        tree, backup = Path(tmp)/"next", Path(tmp)/"previous"
        cached = CACHE/"sources"/rev
        if cached.is_dir() and source_matches(repo, rev, cached):
            cached.rename(tree)
        else:
            materialize(repo, pin, tree)
            require(source_matches(repo, rev, tree), "Export differs from the locked Git tree")
        if present:
            SOURCE.rename(backup)
        try:
            tree.rename(SOURCE)
            atomic(marker, {"commit": rev})
            if manifest is not None:
                atomic(LOCK, dict(manifest, codex=pin))
        except BaseException:
            if not tree.exists():
                SOURCE.rename(tree)
            if present:
                backup.rename(SOURCE)
            atomic(marker, prior)
            raise


def patch_set():
    result = {}
    for path in sorted(PATCHES.glob("*.patch")):
        require(path.is_file() and not path.is_symlink(), "Invalid patch: " + path.name)
        result[path.name] = path.read_bytes()
    return result


def apply_patches(src, patches):
    if not patches:
        return
    protected = [src/name for name in ("LICENSE", "NOTICE", "codex-rs/Cargo.lock",
                                       "codex-rs/Cargo.toml", "codex-rs/rust-toolchain.toml")]
    before = [digest(p) for p in protected]
    env = dict(PATH=os.environ["PATH"], GIT_CEILING_DIRECTORIES=str(src.parent),
               GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull)
    for name, data in patches.items():
        try:
            subprocess.run(["git", "apply", "-"], cwd=src, input=data, env=env, check=True)
        except subprocess.CalledProcessError as exc:
            raise ValueError("Cannot apply " + name) from exc
    require([digest(p) for p in protected] == before, "Patch changed locked inputs or licenses")


def v8_source(src, args, work):
    # Use the exact locked Rust crate with OpenAI's prebuilt V8, as in the
    # upstream macOS workflow. No Chromium checkout is needed for this mode.
    packages = tomllib.loads((src/"codex-rs/Cargo.lock").read_text())["package"]
    package, = [p for p in packages if p["name"] == "v8"]
    url = "https://github.com/openai-oss-forks/rusty_v8.git"
    version = package["version"]
    require(re.fullmatch(r"\d+\.\d+\.\d+", version), "Unrecognized V8 version")
    rev = package["source"].split("#")[-1]
    require(package["source"] == f"git+{url}?rev={rev}#{rev}", "Unexpected V8 source")
    repo = repository("v8.git", url, rev, args)
    vendor = work/"vendor"
    crate = vendor/"v8"
    unpack(repo, rev, crate)
    require(tomllib.loads((crate/"Cargo.toml").read_text())["package"]["version"] == version,
            "V8 crate version mismatch")
    files = {str(p.relative_to(crate)): digest(p) for p in crate.rglob("*") if p.is_file()}
    atomic(crate/".cargo-checksum.json", dict(files=files, package=None))
    config = work/"source.toml"
    config.write_text(f'[source.v8-upstream]\ngit = "{url}"\nrev = "{rev}"\n'
                      f'replace-with = "v8-local"\n[source.v8-local]\ndirectory = {json.dumps(str(vendor))}\n')
    return version, config


def v8_inputs(src, version, offline):
    manifest = (src/"MODULE.bazel").read_text()
    out = CACHE/"v8"/version
    out.mkdir(parents=True, exist_ok=True)
    assets = {}
    for var, name in (("RUSTY_V8_ARCHIVE", f"librusty_v8_ptrcomp_sandbox_release_{TARGET}.a.gz"),
                      ("RUSTY_V8_SRC_BINDING_PATH", f"src_binding_ptrcomp_sandbox_release_{TARGET}.rs")):
        url = f"https://github.com/openai/codex/releases/download/rusty-v8-v{version}/{name}"
        entry, = [s for s in re.findall(r"http_file\((.*?)\n\)", manifest, re.S)
                  if f'downloaded_file_path = "{name}"' in s and f'"{url}"' in s]
        expected, = re.findall(r'sha256 = "([0-9a-f]{64})"', entry)
        dest = out/name
        if not dest.is_file():
            require(not offline, "Missing " + name)
            with tempfile.NamedTemporaryFile(dir=out) as tmp:
                subprocess.run(["curl", "-qfsSL", "--proto", "=https", "--retry", "1",
                                "--connect-timeout", "20", "--max-time", "240", url, "-o", tmp.name], check=True)
                require(digest(Path(tmp.name)) == expected, "Downloaded V8 digest mismatch")
                os.link(tmp.name, dest)
        require(digest(dest) == expected, "Cached V8 digest mismatch: " + name)
        assets[var] = str(dest)
    return assets


def latest_stable(tags):
    # Resolve annotated tags to the actual commit. Never compare versions as strings.
    releases = {}
    for line in tags.splitlines():
        match = re.fullmatch(r"([0-9a-f]{40})\s+refs/tags/rust-v(\d+)\.(\d+)\.(\d+)(\^\{\})?", line)
        if match:
            version = tuple(map(int, match.group(2, 3, 4)))
            if match[5] or version not in releases:
                releases[version] = match[1]
    require(releases, "No stable release tags")
    version = max(releases)
    return ".".join(map(str, version)), releases[version]


def toolchain(pin, offline):
    env = dict(os.environ, RUSTUP_HOME=str(CACHE/"rustup"))
    rust = pin["rust"]
    require(re.fullmatch(r"\d+\.\d+\.\d+", rust), "Invalid toolchain")
    tool = CACHE/"rustup/toolchains"/f"{rust}-{TARGET}"/"bin"
    if not (tool/"rustc").is_file():
        require(not offline, "Missing isolated Rust " + rust)
        subprocess.run(["rustup", "toolchain", "install", rust, "--profile", "minimal",
                        "--no-self-update"], check=True, env=env, timeout=600)
    require(output(tool/"rustc", "--version").startswith("rustc "+rust+" "), "Wrong rustc")
    return tool


def cache_id(pin, config, tool, patches):
    # The relocation did not change the unpatched Cargo recipe. Scope the
    # alias to one reviewed script revision, never to future build changes.
    config = config.copy()
    aliases = config.pop("compatible_recipes", {})
    script = digest(Path(__file__))
    recipe = aliases.get(script, script)
    if patches:
        recipe = key([script, [(name, hashlib.sha256(data).hexdigest())
                                for name, data in patches.items()]])
    return key(dict(pin=pin, config=config, rustc=output(tool/"rustc", "-vV"),
                    sdk=output("xcrun", "--sdk", "macosx", "--show-sdk-build-version"), compiler=output("xcrun", "clang", "--version"),
                    recipe=recipe))


def adapter_id():
    sources = ROOT/"core/agent-adapter"
    paths = [ROOT/"Cargo.lock", ROOT/"scripts/check_agent_adapter.py", *sources.rglob("*.rs"),
             *sources.rglob("*.toml")]
    return key({str(p.relative_to(ROOT)): digest(p) for p in paths})


def verified(folder, build_id, checked=False):
    receipt = json.loads((folder/"build.json").read_bytes())
    require(receipt.get("build_id") == build_id and
            set(receipt["files"]) == {"codex", "LICENSE", "NOTICE"}, "Unexpected build receipt")
    for name in ("codex", "LICENSE", "NOTICE"):
        f = folder/name
        require(not f.is_symlink() and f.is_file() and digest(f) == receipt["files"][name],
                "Corrupt build artifact: "+name)
    require(os.access(folder/"codex", os.X_OK), "CLI is not executable")
    check_private_paths(folder/"codex")
    if checked:
        require(receipt.get("tested_adapter") == adapter_id(), "Run ./dev engine check codex first")
    return receipt


def compile_engine(repo, pin, config, tool, build_id, folder, args, patches):
    if folder.exists():
        return verified(folder, build_id)
    with tempfile.TemporaryDirectory(dir=CACHE) as tmp:
        work = Path(tmp)
        src = work/"source"
        materialize(repo, pin, src)
        apply_patches(src, patches)
        lock = src/"codex-rs/Cargo.lock"
        lock.write_bytes(release_lock(lock.read_bytes(), pin["version"]))
        require(digest(lock) == pin["build_lock_sha256"], "Unexpected effective lock")
        version, override = v8_source(src, args, work)
        assets = v8_inputs(src, version, args.offline)
        env = {k: v for k, v in git_env(args.ssh).items() if k.startswith("GIT_") or
               k in ("HOME", "TMPDIR", "LANG", "SSH_AUTH_SOCK")}
        env.update(assets, PATH=str(tool)+":/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin",
                   CARGO_HOME=str(CACHE/"cargo"), CARGO_TARGET_DIR=str(CACHE/"target"),
                   DYLD_FALLBACK_LIBRARY_PATH=str(tool.parent/"lib"),
                   DEVELOPER_DIR=output("xcode-select", "-p"), CARGO_INCREMENTAL="0", CARGO_NET_RETRY="1", CARGO_HTTP_TIMEOUT="45",
                   CARGO_NET_GIT_FETCH_WITH_CLI="true")
        # Cargo, the toolchain and V8 are private to this independent build.
        # Preserve the pinned source, flags and features; normalize compiler
        # paths before producing the binary and before calculating its pin.
        mappings=[(Path.home(),"/orange-home"),(CACHE,"/orange-codex"),(work,"/orange-engine-build")]
        require(all("\x1f" not in str(path) for path,_ in mappings),"Unsupported compiler path")
        flags=shlex.join([f"-ffile-prefix-map={k}={v}" for k,v in mappings])
        env.update(CARGO_ENCODED_RUSTFLAGS="\x1f".join(
            f"--remap-path-prefix={k}={v}" for k,v in mappings), CFLAGS=flags, CXXFLAGS=flags,
            TZ="UTC", ZERO_AR_DATE="1")
        # age 0.12.1 uses RustEmbed for its translations. Its debug build
        # reads the developer's absolute registry/i18n path at runtime. Use
        # the packaged asset mode for both the derive site and the crate
        # defining Filenames. They must agree on the Embedded variant.
        # The upstream lock, CLI profile and Orange test assertions stay intact.
        resources = []
        if config["profile"] == "dev-small":
            for package in ("age", "rust-embed"):
                prefix = "profile.dev-small.package." + package
                resources.extend(["--config", prefix+".debug-assertions=false",
                                  "--config", prefix+".overflow-checks=true"])
        cmd = [tool/"cargo", "--config", override, *resources, "build", "--locked", "--profile", config["profile"],
               "--jobs", str(config["jobs"]), "-p", config["package"], "--bin", config["binary"],
               "--target", TARGET]
        if args.offline:
            cmd.append("--offline")
        subprocess.run(cmd, cwd=src/"codex-rs", env=env, check=True, timeout=5400)
        require(digest(lock) == pin["build_lock_sha256"], "Upstream build changed lock")
        cli = CACHE/"target"/TARGET/config["profile"]/"codex"
        stage = work/"output"
        stage.mkdir()
        shutil.copy2(cli, stage/"codex")
        check_private_paths(stage/"codex")
        for name in ("LICENSE", "NOTICE"):
            shutil.copyfile(src/name, stage/name)
        require(output(stage/"codex", "--version", cwd=work, env={"HOME": tmp, "PATH": "/usr/bin:/bin"},
                       timeout=15) == "codex-cli "+pin["version"], "Unexpected CLI version")
        receipt = dict(build_id=build_id, source=pin, files={p.name: digest(p) for p in stage.iterdir()})
        atomic(stage/"build.json", receipt)
        folder.parent.mkdir(exist_ok=True)
        stage.rename(folder)
        return verified(folder, build_id)


def check(folder, build_id):
    receipt = verified(folder, build_id)
    adapter = adapter_id()
    rust = tomllib.loads((ROOT/"rust-toolchain.toml").read_text())["toolchain"]["channel"]
    tools = Path(output("rustup", "which", "--toolchain", rust, "cargo")).parent
    env = dict(os.environ, PATH=str(tools)+os.pathsep+os.environ["PATH"], RUSTUP_TOOLCHAIN=rust,
               DYLD_FALLBACK_LIBRARY_PATH=str(tools.parent/"lib"),
               CARGO_BUILD_JOBS="2", CARGO_INCREMENTAL="0", CARGO_PROFILE_DEV_DEBUG="0",
               ORANGE_CODEX_BIN=str(folder/"codex"),
               ORANGE_CODEX_BUILD_SHA256=receipt["files"]["codex"])
    subprocess.run([sys.executable, "-IB", ROOT/"scripts/check_agent_adapter.py"],
                   cwd=ROOT, env=env, check=True, timeout=900)
    require(adapter == adapter_id() and verified(folder, build_id) == receipt,
            "Adapter or engine changed during test")
    receipt["tested_adapter"] = adapter
    atomic(folder/"build.json", receipt)


def stage_engine(folder, build_id):
    receipt = verified(folder, build_id, checked=True)
    target = CACHE/"stage"/build_id/receipt["tested_adapter"]
    if not target.exists():
        target.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=target.parent) as tmp:
            tree = Path(tmp)/"Contents"
            helpers = tree/"Helpers"
            licenses = tree/"Resources/Licenses/Codex"
            helpers.mkdir(parents=True)
            licenses.mkdir(parents=True)
            shutil.copy2(folder/"codex", helpers/"codex")
            for name in ("LICENSE", "NOTICE", "build.json"):
                shutil.copyfile(folder/name, licenses/name)
            tree.rename(target)
    for name, sha in receipt["files"].items():
        path = target/("Helpers" if name == "codex" else "Resources/Licenses/Codex")/name
        require(not path.is_symlink() and digest(path) == sha, "Staged artifact changed")
    return target


def execute(args):
    config = tomllib.loads(CONFIG.read_text())
    require(config["repository"] == UPSTREAM and config["target"] == TARGET and
            config["binary"] == "codex" and config["package"] == "codex-cli", "Wrong target or source")
    manifest = json.loads(LOCK.read_bytes())
    pin = manifest["codex"]
    require(manifest["schema"] == 1 and re.fullmatch(r"\d+\.\d+\.\d+", pin["version"]),
            "Only stable Codex versions are supported")
    if args.action == "status":
        print("Codex", pin["version"], pin["commit"], config["target"], "Rust", pin["rust"])
        return
    rev = pin["commit"]
    if args.action == "update":
        require(not args.offline, "Update requires remote release tags")
        version, rev = latest_stable(output("git", "ls-remote", "--tags", UPSTREAM,
                                          "refs/tags/rust-v*", env=git_env(args.ssh), timeout=120))
        require(tuple(map(int, version.split("."))) >= tuple(map(int, pin["version"].split("."))),
                "Refusing downgrade")
        require(version != pin["version"] or rev == pin["commit"], "Release tag was moved")
    repo = repository("upstream.git", UPSTREAM, rev, args)
    if args.action == "update":
        pin = source_pin(repo, rev)
        require(pin["version"] == version, "Tag and crate version disagree")
    require(source_pin(repo, rev) == pin, "Source does not match engines.lock")
    marker = CACHE/"source.json"
    current = json.loads(marker.read_bytes()).get("commit") if marker.is_file() else None
    if args.action == "fetch" or (args.action in ("build", "check") and
                                  (current != rev or not SOURCE.exists())):
        publish_source(repo, pin)
    if args.action == "fetch":
        print(SOURCE)
        return
    require(platform.system() == "Darwin" and platform.machine() == "arm64", "Expected Apple Silicon macOS")
    tool = toolchain(pin, args.offline)
    patches = patch_set()
    build_id = cache_id(pin, config, tool, patches)
    folder = CACHE/"builds"/build_id
    if args.action == "stage":
        print(stage_engine(folder, build_id))
        return
    if args.action == "env":
        receipt = verified(folder, build_id, checked=True)
        print("export ORANGE_CODEX_BIN=" + shlex.quote(str(folder/"codex")))
        print("export ORANGE_CODEX_BUILD_SHA256=" + receipt["files"]["codex"])
        return
    receipt = compile_engine(repo, pin, config, tool, build_id, folder, args, patches)
    if args.action in ("check", "update"):
        check(folder, build_id)
    if args.action == "update":
        require(json.loads(LOCK.read_bytes()) == manifest and patch_set() == patches,
                "Lock or patches changed during update")
        publish_source(repo, pin, manifest)
    print("Codex", pin["version"], receipt["files"]["codex"], folder/"codex")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("status", "fetch", "build", "check", "env", "stage", "update"))
    parser.add_argument("engine", choices=("codex",))
    parser.add_argument("--offline", action="store_true")
    parser.add_argument("--ssh", action="store_true", help="Use existing GitHub SSH for Git fetches only")
    args = parser.parse_args()
    os.umask(0o077)
    migrate_cache()
    CACHE.mkdir(parents=True, exist_ok=True)
    with (CACHE/".lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        execute(args)


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, KeyError, subprocess.SubprocessError) as exc:
        sys.exit(f"Engine operation stopped: {exc}")
