#!/usr/bin/env python3.12
"""Package the six independently reproduced local personal binaries and locked notices."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tarfile
import tempfile
from platform_payload import write_archive
from rust_notices import notices

ROOT=Path(__file__).resolve().parents[1]
PROGRAMS=("orange-user-api","orange-worker","orange-worker-gateway","orange-personal-node","network-coordinator","network-relay")


def sha(data):
    return hashlib.sha256(data).hexdigest()


def git(*args):
    return subprocess.check_output(["git",*args],cwd=ROOT)


def main():
    cli=argparse.ArgumentParser()
    cli.add_argument("--native-source",required=True)
    cli.add_argument("--vendor",type=Path,required=True)
    cli.add_argument("--inputs-only",action="store_true")
    a=cli.parse_args()
    native=a.native_source
    if not re.fullmatch("[a-f0-9]{40}",native) or not __debug__:
        raise ValueError("Full commit and assertions required")
    packaging=git("rev-parse","HEAD").decode().strip()
    git("merge-base","--is-ancestor",native,packaging)
    changes=git("diff","--relative","--name-only",native,packaging,"--",".").decode().splitlines()
    # Reviewed test-only changes after 7b08ebf. These modules are not build
    # inputs or payloads. New revisions still need an explicit review.
    probes = {
        "scripts/check-personal-http-metrics.py": "c2b5c81219c02577b9d8827e93c588e7a14e186e",
        "scripts/check-personal-media.py": "31f056e655733515899acdedae2cbf7fcd45ae65",
        "scripts/check-real-agent.py": "d2672e3ead729498df65f765b6352e4e57c81de7",
        "scripts/personal_create_acceptance.py": "bfc389f615ef51dbb0deaea2fcde19b8671797ce",
        "scripts/personal_edit_acceptance.py": "02b1ff91f3f4f9055c6dc6763cbdb36c90fe57cf",
    }
    def reviewed(path):
        if path.startswith("distribution/personal/") or path in (
                "scripts/package-personal-service.py", "scripts/check-personal-job-grants.py"):
            return True
        return (native=="7b08ebf1dff408b5c0c74b604e0f595182099bb2" and path in probes
                and git("rev-parse",packaging+":./"+path).decode().strip()==probes[path])
    if git("status","--porcelain","--",".") or not all(map(reviewed,changes)):
        raise ValueError("Unreviewed changes since the native build")
    # Package the lock actually used by the isolated server build, omitting
    # desktop dependencies and preserving the existing payload filenames.
    import runpy
    shared = runpy.run_path(str(ROOT.parent / "scripts/export_shared_workspace.py"))
    for area in ("Cargo.toml","Cargo.lock","core","network","services","scripts/export_shared_workspace.py",
                 "apps/desktop/scripts/rust_release_paths.py"):
        if subprocess.check_output(["git","status","--porcelain","--",area],cwd=ROOT.parent) or subprocess.run(
                ["git","diff","--quiet",native,packaging,"--",area],cwd=ROOT.parent).returncode:
            raise ValueError("Shared build input changed: "+area)
    with tempfile.TemporaryDirectory() as tmp:
        tree=Path(tmp)/"source"
        shared["export"](tree,native,"server")
        projected_lock=(tree/"Cargo.lock").read_bytes()
    def blob(path):
        if path=="Cargo.lock":
            return projected_lock
        if path.startswith("crates/"):
            return git("show",native+":core/"+path.removeprefix("crates/"))
        if path.startswith("services/network-"):
            return git("show",native+":network/"+path.removeprefix("services/"))
        if path.startswith("services/"):
            return git("show",native+":"+path)
        return git("show",native+":./"+path)
    files={path:blob(path) for path in ("Cargo.lock","contracts/openapi/personal-job-recovery.v1.json","contracts/openapi/personal-supply.v1.json",
        "contracts/openapi/personal-media.v1.json","docs/personal-media.md","crates/protocol/src/personal_media.rs","crates/model-runtime/src/personal_media.rs",
        "contracts/openapi/personal-text-stream.v1.json","docs/personal-text-stream.md","crates/protocol/src/personal_stream.rs",
        "contracts/openapi/personal-text-cancel.v1.json","docs/personal-text-cancel.md",
        "contracts/openapi/personal-text-result.v1.json","docs/personal-text-result.md","crates/protocol/src/personal_result.rs",
        "contracts/openapi/personal-wallet-activity.v1.json","docs/personal-wallet-activity.md",
        "contracts/openapi/personal-refunds.v1.json","contracts/openapi/personal-checkout.v1.json","contracts/openapi/personal-usd-vouchers.v1.json","docs/personal-checkout.md",
        "contracts/openapi/personal-text-order.v1.json","docs/personal-text-order.md",
        "contracts/openapi/personal-sharing.v1.json","contracts/openapi/personal-directory.v1.json","contracts/openapi/personal-delivery-reviews.v1.json","docs/personal-delivery-reviews.md",
        "contracts/personal-node/network_v1.rs","crates/protocol/src/personal_sharing.rs","services/network-coordinator/README.md",
        "crates/protocol/src/personal_order.rs","contracts/openapi/artifacts.v1.json","contracts/openapi/account.v1.json","docs/user-job-queries.md",
        "config/worker-isolation-release.v1.json","config/worker-development.example.json",
        "contracts/proto/worker.proto","crates/protocol/src/gpu_cleanup.rs","crates/protocol/generation.lock.json")}
    files["personal-key.py"]=blob("distribution/platform/personal-key.py")
    for name in ("user-oidc.example.json","worker-gateway.example.json"):
        files["config/"+name]=blob("distribution/platform/config/"+name)
    for path in ("README.md","verify.py","job-ingress.py","trial.py","transfer.py","transfer_objects.py"):
        files[path]=git("show",packaging+":./distribution/personal/"+path)
    migrations=git("ls-tree","--full-tree","-r","--name-only",native,"--","services/control-plane/migrations").decode().splitlines()
    if len(migrations)!=143 or [Path(path).name for path in migrations[-29:]]!=["0115_personal_job_grants.sql","0126_personal_job_pairing.sql","0127_personal_supply.sql","0128_personal_supply_interrupt.sql","0129_personal_contribution.sql","0130_personal_supply_statement.sql","0131_personal_text_orders.sql","0132_personal_test_checkout.sql","0133_personal_wallet_activity.sql","0134_personal_text_result.sql","0135_personal_text_cancel.sql","0136_personal_text_stream.sql","0137_personal_media.sql","0138_personal_trial.sql","0139_personal_market.sql","0140_personal_delivery_dialogue.sql","0141_personal_selection.sql","0142_personal_source_rates.sql","0143_personal_supply_sharing.sql","0144_personal_regional_checkout.sql","0145_personal_refunds.sql","0146_personal_rate_bands.sql","0147_personal_region_admission.sql","0148_personal_gpu_profiles.sql","0149_personal_public_index.sql","0150_personal_trial_writer.sql","0151_personal_usd_vouchers.sql","0152_personal_voucher_returns.sql","0153_personal_independent_market.sql"]:
        raise ValueError("Unexpected schema inventory")
    for entry in migrations:
        files["migrations/"+Path(entry).name]=blob(entry)
    count,missing=notices(files,a.vendor.resolve(strict=True),files["Cargo.lock"],blob)
    if missing or count==0:
        raise ValueError("Unverified dependency inventory")
    if a.inputs_only:
        print(json.dumps(dict(locked=count,missing=missing,migrations=len(migrations))))
        return
    folder=ROOT/".local/personal-release"/native
    report=json.loads((folder/"native-build.json").read_bytes())
    if (report["profile"]!="personal" or report["source_commit"]!=native or report["target"]!="aarch64-apple-darwin"
            or not report["reproducible"] or len(report["builds"])!=2 or report["builds"][0]!=report["builds"][1]
            or set(report["builds"][0])!=set(PROGRAMS)):
        raise ValueError("Incomplete personal builds")
    for name in PROGRAMS:
        executable=folder/name
        if executable.is_symlink() or not executable.is_file():
            raise ValueError("Invalid binary")
        payload=executable.read_bytes()
        if sha(payload)!=report["builds"][0][name]:
            raise ValueError("Unverified release executable")
        files["bin/"+name]=payload
    manifest=dict(profile="personal-macos-arm64-v1",native_source=native,packaging=packaging,
        schema_version=153,sha256={name:sha(data) for name,data in files.items()})
    files["manifest.json"]=(json.dumps(manifest,indent=2,sort_keys=True)+"\n").encode()
    with tempfile.TemporaryDirectory(dir=folder) as work:
        work=Path(work)
        first=work/"a.tar.gz";second=work/"b.tar.gz"
        write_archive(first,files)
        write_archive(second,files)
        if first.read_bytes()!=second.read_bytes():raise ValueError("Non-reproducible archives")
        with tarfile.open(first) as bundle:bundle.extractall(work,filter="data")
        root=work/"orange-platform"
        verify=[sys.executable,"-I",root/"verify.py"]
        subprocess.run(verify,cwd=root,check=True)
        with (root/"personal-key.py").open("ab") as f:f.write(b" ")
        bad=subprocess.run(verify,cwd=root,capture_output=True)
        if not bad.returncode or b"Digest mismatch: personal-key.py" not in bad.stderr:
            raise ValueError("Tampered key tool accepted")
        digest=sha(first.read_bytes())
        name="orange-personal-macos-arm64-"+digest[:16]+".tar.gz"
        archive=folder/name
        if not archive.exists():os.link(first,archive)
        if archive.is_symlink() or sha(archive.read_bytes())!=digest:
            raise ValueError("Conflicting archive")
        print(json.dumps(dict(archive=name,bytes=archive.stat().st_size,sha256=digest,locked=count,
            missing=missing,identical_archives=2,native_source=native,packaging=packaging,
            schema_version=153,migrations=len(migrations),tampered_copy_refused=True)))


if __name__=="__main__":
    main()
