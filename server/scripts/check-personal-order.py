#!/usr/bin/env python3.12
"""Run only personal text order admission or read-only result checks. Private loopback services and development credits."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile
import sys
from urllib.parse import unquote, urlsplit
from contextlib import ExitStack

from local_test_model_memory import weight_slot
from owned_postgres import database
from voucher_fixture import voucher_database

ROOT = Path(__file__).resolve().parents[1]


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--environment", type=Path, default=ROOT / ".local")
    mode=cli.add_mutually_exclusive_group()
    mode.add_argument("--cancel",action="store_true",help="Exercise reviewed personal cancellations")
    mode.add_argument("--stream",action="store_true",help="Check temporary previews and the commit boundary")
    mode.add_argument("--result",action="store_true",help="Check personal answer access with a committed text fixture")
    mode.add_argument("--gpu",action="store_true",help="Isolated personal public order on a temporary Linux mTLS contributor")
    cli.add_argument("--gpu-market",nargs="?",const="race",choices=["race","public-first"],help="Two separately authorized buyers compete for one real shared GPU slot")
    cli.add_argument("--gpu-handoff",type=Path,help="Private barrier directory shared with the paired desktop handoff driver")
    cli.add_argument("--gpu-waiter",action="store_true",help="Verify another temporary, unarmed Worker waits for the same account without obtaining a grant")
    cli.add_argument("--gpu-contention",action="store_true",help="Hold only the disposable Worker engine lease before dispatch and verify a safe pre-start rejection")
    cli.add_argument("--gpu-recovery",action="store_true",help="Simulate a local receipt write failure in the disposable Worker journal")
    cli.add_argument("--gpu-voucher", action="store_true", help="Fund the single GPU order with a USD test card, verify result and reconcile the unused balance")
    cli.add_argument("--independent", action="store_true", help="Use an isolated independent USD market with no platform fee for --voucher")
    cli.add_argument("--gpu-host")
    cli.add_argument("--gpu-socket",type=Path)
    cli.add_argument("--gpu-binary",type=Path)
    cli.add_argument("--gpu-sha256")
    cli.add_argument("--region-seconds",type=int,default=0,help="Continue the regional load case with repeated HK admission faults for up to 360 seconds")
    cli.add_argument("--index-clusters",type=Path,help="Optional private test cluster URL directory for --regional-indexes")
    cli.add_argument("--regional-indexes",action="store_true",help="Use four additional disposable index databases with --regions")
    mode.add_argument("--regions",action="store_true",help="Regional outage, restore and single-writer generation checks")
    mode.add_argument("--pricing",action="store_true",help="Two approved rates with three local CPU deliveries")
    mode.add_argument("--competition",action="store_true",help="Two buyers racing for the same final device slot")
    mode.add_argument("--free-order",action="store_true",help="Explicitly free offer, single job quota, no reserve")
    mode.add_argument("--voucher",action="store_true",help="USD card, official 5% rate, real CPU settlement in a fresh isolated database")
    mode.add_argument("--first-order",action="store_true",help="New buyer, local merchant protocol fixture, purchase lot and first inference")
    mode.add_argument("--selection",action="store_true",help="Isolated explicit source orders, mixed test balances and real local CPU inference")
    mode.add_argument("--directory",action="store_true",help="Read only personal offers with independent friend and public scopes")
    mode.add_argument("--trial",action="store_true",help="Verify invited-only limits and gift-only charging")
    cli.add_argument("--dialogue",choices=["delivery","quality"],help="Check bilateral delivery evidence under isolated personal grants")
    cli.add_argument("--review-desktop",type=Path,help="Reviewed desktop project containing the personal review acceptance driver")
    cli.add_argument("--review-bridge",type=Path,help="Matching library for the desktop driver")
    cli.add_argument("--settle-purchase", action="store_true", help="Desktop purchase of public capacity, disputes, provider credit release, remaining refund and statement in the disposable trial")
    cli.add_argument("--order-desktop",type=Path,help="Desktop source tree for the --voucher, --first-order or --settle-purchase private TLS bridge check")
    cli.add_argument("--order-bridge",type=Path,help="Native development library for this desktop commit")
    cli.add_argument("--codex", action="store_true", help="Use a verified local Codex build for the disposable desktop shared model request")
    args=cli.parse_args()
    if args.independent and not args.voucher:
        cli.error("--independent requires --voucher")
    if args.gpu_voucher and (not args.gpu or any((args.gpu_market, args.gpu_contention, args.gpu_recovery,
                                                args.gpu_waiter, args.gpu_handoff, args.settle_purchase))):
        cli.error("--gpu-voucher requires --gpu with a single unmodified test Worker")
    if args.codex and not (args.first_order and args.order_desktop and args.order_bridge and
                           os.environ.get("ORANGE_CODEX_BIN") and os.environ.get("ORANGE_CODEX_BUILD_SHA256")):
        cli.error("--codex requires the local engine environment and desktop --first-order fixture")
    if args.index_clusters and not args.regional_indexes:
        cli.error("--index-clusters requires --regional-indexes")
    if args.regional_indexes and not args.regions:
        cli.error("--regional-indexes requires --regions")
    if not 0<=args.region_seconds<=360 or (args.region_seconds and not args.regions):
        cli.error("--region-seconds requires --regions and a duration between 0 and 360 seconds")
    if args.gpu_market and (not args.gpu or args.gpu_contention or args.gpu_recovery or args.gpu_handoff or args.gpu_waiter):
        cli.error("--gpu-market requires --gpu alone")
    if args.gpu_handoff and (not args.gpu or args.gpu_waiter or args.gpu_contention or args.gpu_recovery):
        cli.error("--gpu-handoff requires a single normal isolated GPU order")
    if args.gpu_waiter and (not args.gpu or args.gpu_recovery or args.gpu_contention):
        cli.error("--gpu-waiter requires one normal GPU order")
    if args.gpu_contention and (not args.gpu or args.gpu_recovery):
        cli.error("--gpu-contention requires --gpu without --gpu-recovery")
    if args.gpu_recovery and not args.gpu:
        cli.error("--gpu-recovery requires --gpu")
    if args.settle_purchase and (not (args.first_order or args.gpu) or not args.order_desktop or
                                 any((args.gpu_market, args.gpu_contention, args.gpu_recovery, args.gpu_handoff, args.gpu_waiter))):
        cli.error("--settle-purchase requires the desktop and a single --first-order or --gpu trial")
    if bool(args.order_desktop)!=bool(args.order_bridge) or (args.order_desktop and not (args.first_order or args.voucher or args.settle_purchase)):
        cli.error("Use --order-desktop and --order-bridge together for a purchase trial")
    if bool(args.review_desktop)!=bool(args.review_bridge) or (args.review_desktop and args.dialogue!='quality'):
        cli.error('The paired desktop and library require --trial --dialogue quality')
    if args.dialogue and not args.trial:
        cli.error("--dialogue requires --trial")
    private = args.environment.resolve(strict=True)
    runtime = private / "model-runtime"
    model = json.loads((ROOT / "config/local-model.lock.json").read_bytes())["model"]
    if model["repository"] != "Qwen/Qwen2.5-0.5B-Instruct-GGUF":
        raise ValueError("Only the approved 0.5B test pin is allowed")
    config = private / "identity/user-config.json"
    issuer = urlsplit(json.loads(config.read_bytes())["issuer"])
    if issuer.hostname not in ("localhost", "127.0.0.1", "::1"):
        raise ValueError("Local identity required")
    env = {k: v for k, v in os.environ.items() if not k.startswith(("ORANGE_", "STRIPE_"))}
    if args.independent:
        env["ORANGE_TEST_INDEPENDENT_MARKET"]="1"
    individual_modes = ("voucher","gpu","regions","pricing","competition","free_order", "first_order", "selection", "directory", "trial", "stream", "cancel", "result")
    selected = next((mode for mode in individual_modes if getattr(args, mode)), "1")
    pilot = selected in {"voucher","gpu","regions","pricing","competition","free_order", "first_order", "selection", "directory", "trial"}
    env.update(CARGO_NET_OFFLINE="true", ORANGE_PERSONAL_ORDER_TEST=selected.removesuffix("_order"),
               ORANGE_TEST_USER_CONFIG_FILE=str(config), ORANGE_TEST_MODEL_RUNTIME_ROOT=str(runtime))
    weight = runtime / (model["sha256"] + ".gguf")
    prefix = "orange_trial_" if pilot else "orange_text_order_"
    target = voucher_database(prefix, env) if args.voucher or args.gpu_voucher else database(private / "database-url", prefix)
    with ExitStack() as indexes, weight_slot(weight, model), target as (_, url), tempfile.TemporaryDirectory(prefix="oa-personal-") as work:
        env["ORANGE_TEST_DATABASE_URL"] = url
        if args.regions:
            env["ORANGE_PERSONAL_MATCH_SECONDS"]=str(args.region_seconds)
        if args.regional_indexes:
            endpoints=[]
            for region in ("us","jp","cn","hk"):
                root=args.index_clusters/region if args.index_clusters else private
                name, dsn=indexes.enter_context(database(root/"database-url", f"orange_index_{region}_"))
                base=urlsplit(dsn)
                endpoints.append(dict(region=region, database=name,
                    address="127.0.0.1" if base.hostname=="localhost" else base.hostname,
                    port=base.port or 5432, username=unquote(base.username or ""),
                    password=unquote(base.password or "")))
            path=Path(work)/"replicas.json"
            path.touch(mode=0o600)
            path.write_text(json.dumps(endpoints))
            env["ORANGE_TEST_REGION_FILE"]=str(path)
        if args.gpu:
            if not all((args.gpu_host,args.gpu_socket,args.gpu_binary,args.gpu_sha256)):
                cli.error("GPU test requires an existing control socket and a pinned orange-worker binary")
            if args.gpu_voucher:
                env["ORANGE_TEST_GPU_VOUCHER"]="1"
            if args.gpu_market:
                env["ORANGE_TEST_GPU_MARKET"]=args.gpu_market
            if args.gpu_handoff:
                env["ORANGE_TEST_GPU_HANDOFF"]=str(args.gpu_handoff)
            if args.gpu_waiter:
                env["ORANGE_TEST_GPU_WAITER"]="1"
            if args.gpu_contention:
                env["ORANGE_TEST_GPU_CONTENTION"]="1"
            if args.gpu_recovery:
                env["ORANGE_TEST_GPU_RECOVERY"]="1"
            env.update(ORANGE_TEST_GPU_HOST=args.gpu_host,ORANGE_TEST_GPU_SOCKET=str(args.gpu_socket.resolve(strict=True)),
                ORANGE_TEST_GPU_BINARY=str(args.gpu_binary.resolve(strict=True)),ORANGE_TEST_GPU_DIGEST=args.gpu_sha256)
        if args.settle_purchase:
            env["ORANGE_TEST_SETTLE_PURCHASE"]="1"
        if args.settle_purchase or args.voucher:
            finance=config.with_name("admin-config.json").resolve(strict=True)
            if urlsplit(json.loads(finance.read_bytes())["issuer"]).hostname not in ("localhost", "127.0.0.1", "::1"):
                raise ValueError("Local finance identity required")
            env["ORANGE_TEST_OIDC_CONFIG_FILE"]=str(finance)
        if args.codex:
            env.update(ORANGE_CODEX_BIN=os.environ["ORANGE_CODEX_BIN"],
                       ORANGE_CODEX_BUILD_SHA256=os.environ["ORANGE_CODEX_BUILD_SHA256"])
        if args.order_desktop:
            env.update(ORANGE_FIRST_DESKTOP=str(args.order_desktop.resolve(strict=True)),ORANGE_FIRST_BRIDGE=str(args.order_bridge.resolve(strict=True)))
        if args.review_desktop:
            env.update(ORANGE_TRIAL_DESKTOP=str(args.review_desktop.resolve(strict=True)),ORANGE_TRIAL_BRIDGE=str(args.review_bridge.resolve(strict=True)))
        if args.dialogue:
            env["ORANGE_TRIAL_DIALOGUE"]=args.dialogue
        if pilot:
            private_url=Path(work)/"database-url"
            private_url.touch(mode=0o600)
            private_url.write_text(url)
            env.update(ORANGE_TRIAL_DATABASE_FILE=str(private_url),ORANGE_TEST_PYTHON=sys.executable)
        subprocess.run([sys.executable, "-B", "scripts/check-real-worker.py"], cwd=ROOT, env=env,
                       check=True, timeout=1200)


if __name__ == "__main__":
    main()
