#!/usr/bin/env python3.12
"""Assemble a personal preview from verified per-platform builds and local test receipts."""
import argparse
import gzip
import hashlib
import io
import json
import os
from pathlib import Path
import re
import runpy
import subprocess
import sys
import tarfile
import tempfile

from verify_personal_release import require, sha, verify

TOP = Path(__file__).resolve().parents[1]
SERVER = TOP / 'server'
DESK = TOP / 'apps/desktop'
RELEASES = TOP / 'services_plan/execution/artifacts/v05-personal-macos'
VERIFIER = TOP / 'scripts/verify_personal_release.py'


def digest(path):
    with path.open('rb') as stream:
        return sha(stream)


def head(repo):
    require(not subprocess.check_output(['git', 'status', '--porcelain', '--', 'apps/desktop','server','core','network','services','Cargo.toml','Cargo.lock'], cwd=TOP), 'Uncommitted source')
    return subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=repo, text=True).strip()


def install(source, folder, expected):
    require(not source.is_symlink() and digest(source) == expected, 'Input receipt mismatch')
    path = folder / source.name
    if not path.exists():
        with path.open('xb') as dest:
            dest.write(source.read_bytes())
    require(not path.is_symlink() and digest(path) == expected, 'Conflicting artifact')


def project_kit(receipts, build, revision):
    # The kit links the shared Rust core. Reusing a pre-migration executable
    # would preserve the prior runtime even if all other packages match.
    kit = json.loads((receipts / f'project-{build}.json').read_bytes())
    require(kit['source'] == kit['packaging'] == revision and kit['clean_builds'] == 2,
            'Project kit must be rebuilt at the same workspace revision')
    require(kit['archive'] == 'orange-project-macos-arm64-' + kit['sha256'][:16] + '.tar.gz'
            and re.fullmatch('[a-f0-9]{64}', kit['sha256']), 'Unexpected project archive')
    return kit


def worker_bundle(worker, server, root, tag, source):
    config = json.loads((SERVER / 'config/worker-development.example.json').read_bytes())
    require(config['allow_remote_contribution'] is False, 'Contribution must default to off')
    config['contribution'] = {'mode': 'manual'}
    config['nvidia'] = dict(uuid='GPU-aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa', minimum_free_mib=4096,
                            maximum_model_mib=3072, reserve_mib=1024)
    contents = {'orange-worker': worker.read_bytes(), 'SOURCE': (source + '\n').encode(),
                'gpu.example.json': (json.dumps(config, indent=2) + '\n').encode()}
    with tarfile.open(server) as tar:
        for item in tar:
            if item.isfile() and item.name.startswith('orange-platform/licenses/'):
                contents[item.name.removeprefix('orange-platform/')] = tar.extractfile(item).read()
    require('licenses/inventory.json' in contents, 'Missing notices')
    contents['README.md'] = f"""# Orange Worker · {tag}

仅供 Linux x86_64 单卡开发试点。先执行 `sha256sum -c SHA256SUMS`。服务端 README 说明了隔离库、证书、审核和驱动要求。自有设备节点和共享 Worker 需在同一 Linux 登录账户下运行，共用显卡锁。

把 gpu.example.json 复制到独立私有目录，权限设为 0600，目录权限 0700。填写实际卡 UUID、模型、预算和证书。默认禁止接单。只有机主决定贡献时才设置 allow_remote_contribution 为 true。使用回环 mTLS 网关和独立的可信隧道。

用 `./orange-worker review-gpu /私有目录/worker.json` 核对配置。完成独立登记与试点授权后，用 `./orange-worker /私有目录/worker.json --allow-one` 接受一次调度。等待账户锁时不会领取任务。未确认回收时保持隔离，保留原目录和凭证。禁止清空租约或重发未知订单。
""".encode()
    contents['SHA256SUMS'] = ''.join(hashlib.sha256(data).hexdigest() + '  ' + name + '\n'
                                     for name, data in sorted(contents.items())).encode()
    archive = root / f'Orange-Worker-{tag}-linux-x64.tar.gz'
    with archive.open('xb') as raw, gzip.GzipFile(filename='', fileobj=raw, mode='wb', mtime=0) as zipped:
        with tarfile.open(mode='w', fileobj=zipped) as tar:
            for name, data in sorted(contents.items()):
                info = tarfile.TarInfo('orange-worker-linux/' + name)
                info.mode = 0o755 if name == 'orange-worker' else 0o644
                info.size = len(data)
                tar.addfile(info, io.BytesIO(data))
    return archive


def assemble(build, previous, receipts):
    folder = RELEASES / f'build-{build}'
    prior = RELEASES / f'build-{previous}'
    require((prior / 'verification.json').is_file(), 'Previous release evidence missing')
    preview = DESK / f'.local/preview/v05-{build}'
    mac = json.loads((preview / 'verify.json').read_bytes())
    ubuntu = json.loads((receipts / f'linux-{build}.json').read_bytes())
    service = json.loads((receipts / f'pack-service{build}').read_text().splitlines()[-1])
    root = SERVER / '.local/personal-release' / service['native_source']
    clean = json.loads((root / 'native-build.json').read_bytes())
    version = f'0.5.0+{build}'
    tag = version.replace('+', '-')
    require(str(mac['update_probe']['build']) == str(build) and ubuntu['version'] == version, 'Build mismatch')
    require(mac['source_commit'] == head(DESK) == ubuntu['desktop'], 'Desktop source mismatch')
    require(service['native_source'] == head(SERVER) == ubuntu['server'], 'Server source mismatch')
    require(mac['source_commit'] == service['native_source'], 'Mixed monorepo commits')
    require(clean['reproducible'] and clean['builds'][0] == clean['builds'][1]
            and service['identical_archives'] == 2 and not service['missing']
            and service['tampered_copy_refused'], 'Service reproduction or notices incomplete')
    require(digest(folder / ubuntu['archive']) == ubuntu['sha256'], 'Wrong Ubuntu archive')
    service_file = root / service['archive']
    install(service_file, folder, service['sha256'])
    tools = project_kit(receipts, build, service['native_source'])
    install(receipts / tools['archive'], folder, tools['sha256'])
    node_root = receipts / f'linux-pair{build}'
    worker = node_root / 'orange-worker'
    hashes = (receipts / f'linux-pair{build}-build').read_text().splitlines()
    require(digest(worker) + '  orange-worker' in hashes, 'Worker cross-build mismatch')
    app = preview / 'orange_desktop.app'
    sys.path.insert(0, str(DESK / 'scripts'))
    desktop = runpy.run_path(str(DESK / 'scripts/package-desktop-release.py'))
    with tempfile.TemporaryDirectory(dir=receipts) as tmp:
        scratch = Path(tmp)
        archive = scratch / f'Orange-Agent-{tag}-macos-arm64.tar.gz'
        inventory = desktop['archive'](app, archive)
        with tarfile.open(archive) as tar:
            tar.extractall(scratch, filter='data')
        extracted = scratch / app.name
        subprocess.run(['codesign', '--verify', '--deep', '--strict', extracted], check=True)
        require(inventory == desktop['archive'](extracted, scratch / 'again.tar.gz')
                and digest(archive) == digest(scratch / 'again.tar.gz'), 'Mac archive not stable')
        install(archive, folder, digest(archive))
        linux = worker_bundle(worker, service_file, scratch, tag, ubuntu['server'])
        install(linux, folder, digest(linux))

    def one(file, prefix):
        matches = [line[len(prefix)+1:] for line in (receipts / file).read_text().splitlines()
                   if line.startswith(prefix + ' ')]
        require(len(matches) == 1, 'Missing or ambiguous evidence for ' + prefix)
        return matches[0]

    def passed(file, needle):
        require(needle in (receipts / file).read_text(), 'Missing test result in ' + file)

    owner = f'handoff-owner{build}'
    order = f'handoff-order{build}'
    database = f'dbcheck{build}'
    region = f'index-release{build}'
    desk = f'desk{build}-trial'
    for result in (order, region):
        passed(result, '1 passed; 0 failed;')
    for result in (owner, desk):
        passed(result, 'All tests passed!')
    paired = json.loads(one(owner, 'NETWORK_UBUNTU_DESKTOP'))
    require(paired['node'] == ubuntu['node'] and paired['handoff_ms'] > 0 and paired['marker_verified']
            and paired['originalPeersPreserved'] and paired['gpu'] == 'released' and paired['retained'] == 0,
            'Unverified device handoff')
    passed(order, 'gpu_receipts=1')
    passed(database, 'repeat=true ledger_entries=0')
    passed(database, 'withdrawn_read=denied')
    passed(database, 'separate_db=true')
    passed(desk, 'approvalCancelled=true applied=true rollback=true')
    passed(region, 'metrics=up,down,up')
    checks = dict(owned_9b=paired, public_pilot_0_5b=one(order, 'PERSONAL_GPU'),
                  local_desktop_first_purchase=one(database, 'PERSONAL_FIRST'),
                  checkout=one(database, 'PERSONAL_DESKTOP'), rollback=one(database, 'PERSONAL_ROLLBACK'),
                  migration=one(database, 'PERSONAL_SERVICE'), project=one(desk, 'DESK_UI'),
                  terminal=one(desk, 'PROJECT_INPUT'), regional={name: one(region, 'PERSONAL_' + name)
                  for name in ('INDEX_SERVICE', 'REGION_LOAD', 'INDEX_CHURN', 'INDEX_REPLACEMENT',
                               'INDEX_COALESCING', 'REGIONS')})
    if service['schema_version'] >= 150:
        # A legacy binary must never open a database containing new trial facts.
        # Distinguish the old-version boundary test from current-schema transfer.
        storage = f's3-release{build}'
        passed(database, 'scope=current_schema_transfer')
        passed(database, 'copy=denied user_api=blocked issuer=blocked modes=apply,verify original_reopened=true')
        passed(storage, '1 passed; 0 failed;')
        passed(storage, 'PASS stale copy denied, live source refused, old database fenced')
        passed(storage, 'PERSONAL_PACKAGE_FINAL unchanged=true')
        passed(storage, 'PERSONAL_PACKAGE sha256=' + service['sha256'])
        passed(storage, 'missing_pin=503 bytes=503 withdrawn=404 fallback=none')
        passed(storage, 'pinned_version=absent newer_version=available audit=denied')
        checks['legacy_boundary'] = one(database, 'PERSONAL_PRIOR')
        checks['versioned_transfer'] = {
            name: one(storage, 'PERSONAL_' + name)
            for name in ('PACKAGE', 'S3_AUDIT', 'S3_RESUME', 'TRANSFER_GAP',
                         'RESTORED', 'S3_READ', 'S3_MISSING', 'WRITER', 'PACKAGE_FINAL')
        }
    if build >= 112:
        before = one(database, 'PERSONAL_PREFLIGHT')
        match = re.fullmatch(r'initial=(\d+\|\d+\|1\|f) after=\1', before)
        require(match and 'meter_skipped=true' in one(database,'PERSONAL_PREFLIGHT_OK'),
                'Unverified migration refusal or changed prior database')
        checks['pre_migration_refusal'] = before
        checks['no_start_side_effects'] = one(database,'PERSONAL_PREFLIGHT_OK')
    sdk = json.loads((DESK / 'config/orange-network.lock.json').read_bytes())
    wires = [json.loads((DESK / 'config' / name).read_bytes())
             for name in ['owned-node.lock.json', 'owned-pool.lock.json', 'owned-run.lock.json']]
    runtime = json.loads((DESK / 'config/runtime.lock.json').read_bytes())
    require(mac['runtime_commit'] == sdk['producer_commit'] == runtime['origin_commit'],
            'Runtime or SDK source differs from the desktop pin')
    for pin in wires + [sdk['enrollment']]:
        require(digest(SERVER / pin['source']) == pin['sha256'] == digest(DESK / pin['snapshot']),
                'Personal node contract mismatch')
    report = dict(verification='Personal development preview. V0.5 acceptance incomplete.',
                  version=version, desktop=mac, desktop_independent_rebuild=False,
                  mac_bridge_sha256=digest(app / 'Contents/Frameworks/orange_desktop_bridge.framework/orange_desktop_bridge'),
                  service=service, clean_service_builds=clean, ubuntu=ubuntu, node_contracts=wires + [sdk['enrollment']],
                  linux_worker=dict(sha256=digest(worker), build='scripts/build-network-linux.sh OUT --handoff',
                                    target='x86_64-unknown-linux-musl', toolchain='Rust 1.97.1, Zig 0.14.1',
                                    profile='offline stripped development', single_build=True),
                  project_tools=tools, project_tools_reused=False, checks=checks,
                  archive_digests={f.name: digest(f) for f in sorted(folder.glob('*.tar.gz'))},
                  sources=dict(server=ubuntu['server'], desktop=ubuntu['desktop'],
                               network=sdk['producer_commit'], runtime=mac['runtime_commit']),
                  limitations=[
                      'Private SSH loopback forwarding on one LAN, no WAN NAT or geographic deployment.',
                      'Development identities, registry and merchant double. No external checkout certification, live transfers or dispatched refunds.',
                      'Flutter test driver with native release bridge, not a clean Finder installation or publisher-signed release.',
                      'The first purchase and matching use the source test harness. The previous release starts only on its own isolated database.',
                      'Same-schema logical handoff on one PostgreSQL cluster. Local filesystem and loopback SeaweedFS only. No external S3, physical clone, or cross-schema ledger restoration claim.',
                      'User API fault and coordinator handoff checks use the first of the two matching service builds.',
                      'Separate Mac and Ubuntu desktop rebuild equivalence, long-term availability and production capacity remain unverified.'])
    data = json.dumps(report, ensure_ascii=False, indent=2) + '\n'
    require(not any(x in data for x in ('/Users/', '/private/', 'postgres://', 'postgresql://',
                                        'BEGIN PRIVATE KEY', '@192.168.')), 'Unexpected private metadata')
    def put(name, payload):
        target = folder / name
        if not target.exists():
            with target.open('xb') as stream:
                stream.write(payload)
        require(target.read_bytes() == payload, 'Conflicting ' + name)

    put('verification.json', data.encode())
    put(VERIFIER.name, VERIFIER.read_bytes())
    put('README.md', (receipts / f'readme{build}.md').read_bytes())
    put('SHA256SUMS', ''.join(digest(p) + '  ' + p.name + '\n'
                            for p in sorted(folder.iterdir()) if p.name != 'SHA256SUMS').encode())
    verify(folder)


if __name__ == '__main__':
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--build', type=int, required=True)
    parser.add_argument('--previous', type=int, required=True)
    parser.add_argument('--receipts', type=Path, required=True)
    args = parser.parse_args()
    require(args.build > args.previous > 0, 'Expected an increasing build number')
    assemble(args.build, args.previous, args.receipts.resolve(strict=True))
