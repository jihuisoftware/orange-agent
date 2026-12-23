#!/usr/bin/env python3.12
"""Offline cross-package consistency check. Does not install or run bundled software."""
from pathlib import Path, PurePosixPath
import argparse
import hashlib
import json
import plistlib
import re
import tarfile


def require(ok, detail):
    if not ok:
        raise ValueError(detail)


def sha(stream):
    return hashlib.file_digest(stream, 'sha256').hexdigest()


def sums(data):
    result = {}
    for line in data.decode('utf-8').splitlines():
        digest, name = line.split('  ', 1)
        require(re.fullmatch('[0-9a-f]{64}', digest) and name and name not in result,
                'Duplicate name or invalid digest')
        result[name] = digest
    return result


def contents(path, prefix, keep):
    digests, data, seen = {}, {}, set()
    total = 0
    with tarfile.open(path, 'r:gz') as bundle:
        for item in bundle:
            member = PurePosixPath(item.name)
            require(member.parts and member.parts[0] == prefix and '..' not in member.parts
                    and item.name == member.as_posix() and member not in seen, 'Invalid archive entry')
            seen.add(member)
            total += item.size
            require(0 <= item.size <= 300_000_000 and total <= 600_000_000 and len(seen) <= 10000,
                    'Archive exceeds the personal preview limits')
            if item.isdir():
                continue
            if item.issym():
                link = PurePosixPath(item.linkname)
                require(prefix == 'orange_desktop.app' and not link.is_absolute() and '..' not in link.parts,
                        'Unexpected archive link')
                continue
            require(item.isfile(), 'Unexpected archive type')
            name = str(member.relative_to(prefix))
            with bundle.extractfile(item) as payload:
                if name in keep:
                    require(item.size <= 4_000_000, 'Oversized manifest')
                    data[name] = payload.read()
                    digests[name] = hashlib.sha256(data[name]).hexdigest()
                else:
                    digests[name] = sha(payload)
    require(set(data) == set(keep), 'Required manifest missing')
    return digests, data


def checked_files(folder):
    checks = folder / 'SHA256SUMS'
    require(checks.is_file() and not checks.is_symlink(), 'Missing checksum manifest')
    inventory = sums(checks.read_bytes())
    require(set(p.name for p in folder.iterdir()) == set(inventory) | {'SHA256SUMS'},
            'Directory must contain only the complete release')
    for name, expected in inventory.items():
        path = folder / name
        require(path.is_file() and not path.is_symlink(), 'Expected release file')
        with path.open('rb') as stream:
            require(sha(stream) == expected, 'Digest mismatch for ' + name)
    return inventory


def verify(folder):
    files = checked_files(folder)
    report = json.loads((folder / 'verification.json').read_bytes())
    version = report['version']
    require(re.fullmatch(r'0\.5\.0\+[1-9][0-9]*', version), 'Unexpected version')
    base, build = version.split('+')
    sources = report['sources']
    require(all(re.fullmatch('[0-9a-f]{40}', source) for source in sources.values()),
            'Unpinned source revision')
    archives = {name: value for name, value in files.items() if name.endswith('.tar.gz')}
    require(len(archives) == 5 and archives == report['archive_digests'], 'Wrong archive set')
    service, ubuntu, project = (report[key] for key in ('service', 'ubuntu', 'project_tools'))
    for record in [service, ubuntu, project]:
        require(archives.get(record['archive']) == record['sha256'], 'Archive receipt mismatch')

    desktop = report['desktop']
    app, metadata = contents(folder / f'Orange-Agent-{base}-{build}-macos-arm64.tar.gz',
                             'orange_desktop.app', ['Contents/Info.plist'])
    plist = plistlib.loads(metadata['Contents/Info.plist'])
    require(plist['CFBundleIdentifier'] == desktop['app_bundle_id']
            and plist['CFBundleShortVersionString'] == base and plist['CFBundleVersion'] == build
            and desktop['source_commit'] == sources['desktop'] and desktop['runtime_commit'] == sources['runtime']
            and desktop['sandboxed'] and desktop['local_signature_verified'], 'Wrong desktop build')
    bridge = app['Contents/Frameworks/orange_desktop_bridge.framework/Versions/A/orange_desktop_bridge']
    if 'mac_bridge_sha256' in report:
        require(bridge == report['mac_bridge_sha256'], 'Bridge mismatch')

    linux, metadata = contents(folder / ubuntu['archive'], 'orange-agent-linux', ['manifest.json'])
    manifest = json.loads(metadata['manifest.json'])
    del linux['manifest.json']
    require(manifest['id'] == ubuntu['release'] and manifest['files'] == linux and manifest['version'] == version
            and linux['node'] == ubuntu['node'] and len(linux) == ubuntu['files']
            and all(manifest[k] == sources[k] == ubuntu[k] for k in ['server', 'desktop']),
            'Ubuntu release mismatch')

    platform, metadata = contents(folder / service['archive'], 'orange-platform', ['manifest.json'])
    manifest = json.loads(metadata['manifest.json'])
    del platform['manifest.json']
    require(manifest['native_source'] == service['native_source'] == sources['server']
            and manifest['sha256'] == platform and manifest['schema_version'] == service['schema_version']
            and len([p for p in platform if p.startswith('migrations/')]) == service['migrations'],
            'Service or migration mismatch')
    if service['schema_version'] >= 150:
        helpers = {'trial.py', 'transfer.py', 'transfer_objects.py', 'migrations/0150_personal_trial_writer.sql'}
        require(helpers <= platform.keys(), 'Missing personal transfer tools')
        checks = report['checks']
        storage = checks['versioned_transfer']
        require(storage['PACKAGE'] == 'sha256=' + service['sha256'] + ' schema=' + str(service['schema_version'])
                and storage['PACKAGE_FINAL'] == 'unchanged=true', 'Unmatched packaged handoff receipt')
        require('copy=denied' in checks['legacy_boundary'] and 'scope=current_schema_transfer' in checks['rollback'],
                'Unverified prior release boundary')
        if int(build) >= 112:
            require(re.fullmatch(r'initial=(\d+\|\d+\|1\|f) after=\1', checks['pre_migration_refusal'])
                    and checks['no_start_side_effects'] == 'old_app_reopened=true meter_skipped=true',
                    'Missing evidence of pre-migration refusal')
            require('new_listener=denied bad_checkpoint=denied' in storage['TRANSFER_GAP']
                    and 'missing_pin=503 bytes=503 withdrawn=404 fallback=none' in storage['S3_READ']
                    and 'answer=200 bytes=verified withdrawn=404' in storage['RESTORED'],
                    'Missing recovery and withdrawal evidence')
    receipt = report['clean_service_builds']
    programs = {name[4:]: value for name, value in platform.items() if name.startswith('bin/')}
    require(len(programs) == 6 and receipt['source_commit'] == sources['server']
            and receipt['builds'] == [programs, programs], 'Independent service builds disagree')

    worker, metadata = contents(folder / f'Orange-Worker-{base}-{build}-linux-x64.tar.gz',
                                'orange-worker-linux', ['SHA256SUMS', 'SOURCE', 'gpu.example.json'])
    del worker['SHA256SUMS']
    config = json.loads(metadata['gpu.example.json'])
    require(sums(metadata['SHA256SUMS']) == worker and worker['orange-worker'] == report['linux_worker']['sha256']
            and metadata['SOURCE'].decode().strip() == sources['server']
            and config['allow_remote_contribution'] is False and config['contribution']['mode'] == 'manual',
            'Worker build or admission defaults mismatch')

    if int(build) > 112:
        require(project['source'] == project['packaging'] == sources['desktop'] == sources['server']
                and project['clean_builds'] == 2 and report['project_tools_reused'] is False
                and sources['network'] == sources['runtime'], 'Mixed monorepo release')
    kit, metadata = contents(folder / project['archive'], 'Orange-Project', ['SHA256SUMS', 'PROGRAMS.sha256'])
    del kit['SHA256SUMS']
    require(kit == sums(metadata['SHA256SUMS']) and kit['orange-project'] == project['binary']
            and all(kit.get(n) == d for n, d in sums(metadata['PROGRAMS.sha256']).items()),
            'Project helper build mismatch')
    print(f'PASS {version}: 5 archives, {len(programs)} service binaries, {len(linux)} Ubuntu files, '
          f'{len(kit)} project files. Local integrity only.')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('folder', nargs='?', type=Path, default=Path(__file__).resolve().parent)
    verify(parser.parse_args().folder)
