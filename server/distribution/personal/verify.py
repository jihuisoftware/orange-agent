"""Verify contents after verifying the SHA-256 of the outer archive."""
import hashlib
import json
from pathlib import Path
import stat


def unique(pairs):
    row=dict(pairs)
    if len(row)!=len(pairs):
        raise ValueError("Duplicate manifest field")
    return row


def main():
    root=Path(__file__).resolve().parent
    files=set()
    for p in root.rglob("*"):
        if p.is_symlink() or not (p.is_dir() or p.is_file()):
            raise ValueError("Linked or irregular bundle member")
        if p.is_file():
            files.add(p.relative_to(root).as_posix())
    manifest=json.loads((root/"manifest.json").read_bytes(),object_pairs_hook=unique)
    if manifest["profile"]!="personal-macos-arm64-v1" or manifest["schema_version"]!=153:
        raise ValueError("Wrong personal distribution")
    expected=manifest["sha256"]
    required={"migrations/0153_personal_independent_market.sql","migrations/0152_personal_voucher_returns.sql","migrations/0151_personal_usd_vouchers.sql","transfer_objects.py","transfer.py","trial.py","contracts/personal-node/network_v1.rs","crates/protocol/src/gpu_cleanup.rs","migrations/0150_personal_trial_writer.sql","migrations/0149_personal_public_index.sql","migrations/0148_personal_gpu_profiles.sql","migrations/0147_personal_region_admission.sql","migrations/0146_personal_rate_bands.sql","migrations/0145_personal_refunds.sql","migrations/0144_personal_regional_checkout.sql","services/network-coordinator/README.md","crates/protocol/src/personal_sharing.rs","migrations/0143_personal_supply_sharing.sql","migrations/0142_personal_source_rates.sql","migrations/0141_personal_selection.sql","contracts/openapi/personal-sharing.v1.json","contracts/openapi/personal-directory.v1.json","migrations/0140_personal_delivery_dialogue.sql","contracts/openapi/personal-delivery-reviews.v1.json","docs/personal-delivery-reviews.md","migrations/0138_personal_trial.sql","migrations/0139_personal_market.sql","contracts/openapi/personal-media.v1.json","docs/personal-media.md","migrations/0137_personal_media.sql",
              "crates/protocol/src/personal_media.rs","crates/model-runtime/src/personal_media.rs","contracts/openapi/personal-text-stream.v1.json","docs/personal-text-stream.md",
              "migrations/0136_personal_text_stream.sql","crates/protocol/src/personal_stream.rs",
              "contracts/openapi/personal-text-cancel.v1.json","docs/personal-text-cancel.md",
              "migrations/0135_personal_text_cancel.sql","contracts/openapi/personal-text-result.v1.json","docs/personal-text-result.md",
              "migrations/0134_personal_text_result.sql","crates/protocol/src/personal_result.rs",
              "contracts/openapi/personal-wallet-activity.v1.json","docs/personal-wallet-activity.md",
              "migrations/0133_personal_wallet_activity.sql","contracts/openapi/personal-refunds.v1.json","contracts/openapi/personal-checkout.v1.json","contracts/openapi/personal-usd-vouchers.v1.json","docs/personal-checkout.md",
              "migrations/0132_personal_test_checkout.sql","contracts/openapi/personal-text-order.v1.json","docs/personal-text-order.md",
              "migrations/0131_personal_text_orders.sql","crates/protocol/src/personal_order.rs"}
    if not required.issubset(expected) or sum(name.startswith("migrations/") for name in expected)!=143:
        raise ValueError("Missing personal order contracts or migrations")
    if files!=set(expected)|{"manifest.json"}:
        raise ValueError("Unexpected file inventory")
    if {name for name in files if name.startswith("bin/")}!={"bin/orange-user-api","bin/orange-worker","bin/orange-worker-gateway","bin/orange-personal-node","bin/network-coordinator","bin/network-relay"}:
        raise ValueError("Unexpected service inventory")
    for name,h in expected.items():
        path=root/name
        with path.open("rb") as source:
            if hashlib.file_digest(source,"sha256").hexdigest()!=h:
                raise ValueError("Digest mismatch: "+name)
        if name.startswith("bin/") and not path.stat().st_mode&stat.S_IXUSR:
            raise ValueError("Not executable: "+name)
    if json.loads((root/"licenses/inventory.json").read_bytes())["without_packaged_notice"]:
        raise ValueError("Missing dependency notices")
    print(json.dumps(dict(verified_files=len(expected),source=manifest["native_source"],profile=manifest["profile"])))


if __name__=="__main__":
    main()
