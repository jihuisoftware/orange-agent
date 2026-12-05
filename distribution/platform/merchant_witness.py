"""Capture comparable sandbox merchant facts while application writers are externally fenced."""
import hashlib
import json
import os
import re
import stat
import subprocess
import tempfile

FORMAT = "orange-postgres-merchant-witness.v1"
# All identifiers are release constants. Order each table by its complete primary key.
TABLES = {
    "test_credit_offers": "merchant_id,offer_id",
    "test_checkout_orders": "order_id",
    "test_credit_fulfillments": "order_id",
    "test_purchase_lots": "order_id",
    "test_job_lot_allocations": "job_id,order_id",
    "test_refund_orders": "refund_id",
    "test_refund_authorizations": "refund_id",
    "test_refund_receipts": "refund_id",
    "test_merchant_event_ids": "merchant_id,event_id",
    "test_stripe_inbox": "merchant_id,event_id",
    "test_stripe_work": "merchant_id,event_id",
    "test_stripe_refund_events": "merchant_id,event_id",
    "test_dispute_work": "merchant_id,dispute_id",
    "test_dispute_inbox": "merchant_id,event_id",
    "test_dispute_observations": "merchant_id,dispute_id,generation",
    "test_spend_policy_fences": "owner_id",
    "wallets": "owner_id",
    "ledger_transactions": "transaction_id",
    "ledger_entries": "transaction_id,account",
}
DIGEST = re.compile(r"[0-9a-f]{64}")
LSN = re.compile(r"[0-9A-F]{1,8}/[0-9A-F]{1,8}")


KEY_FORMAT = "orange-postgres-personal-key-witness.v1"
def relations(domain):
    if domain == FORMAT:
        return TABLES
    if domain == KEY_FORMAT:
        return {"personal_key_recovery_facts":"registry COLLATE \"C\",identity_digest COLLATE \"C\""}
    raise ValueError("Unknown witness format")


def capture(psql, env, domain=FORMAT):
    # Row bodies are hashed inside PostgreSQL. FETCH_COUNT bounds the psql cursor,
    # and Python retains only one SHA-256 per table in the release witness.
    with tempfile.TemporaryFile(mode="w+") as statements:
        statements.write("""BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
            SET LOCAL TIME ZONE 'UTC';
            SET LOCAL DateStyle='ISO, YMD';
            SET LOCAL bytea_output='hex';
            SET LOCAL extra_float_digits=3;
            SELECT json_build_object('system_id',(SELECT system_identifier::text FROM pg_control_system()),
                'database',current_database(),'database_oid',(SELECT oid::text FROM pg_database WHERE datname=current_database()),
                'wal_position',CASE WHEN pg_is_in_recovery() THEN pg_last_wal_replay_lsn() ELSE pg_current_wal_flush_lsn() END);
            """)
        for table, key in relations(domain).items():
            statements.write(f"\nSELECT encode(sha256(convert_to(to_jsonb(t)::text,'UTF8')),'hex') FROM public.{table} t ORDER BY {key};\n")
            statements.write(f"\\echo end-{table}\n")
        statements.write("COMMIT;\n")
        statements.seek(0)
        args = [psql,"-X","-w","-qAt","-v","ON_ERROR_STOP=1","-v","FETCH_COUNT=256","-P","footer=off","-f","-"]
        with subprocess.Popen(args, stdin=statements, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env=env, text=True) as proc:
            try:
                origin = json.loads(proc.stdout.readline())
                metrics = {}
                for table in relations(domain):
                    digest = hashlib.sha256((domain + "\0" + table + "\0").encode())
                    count = 0
                    for line in proc.stdout:
                        value = line.rstrip("\n")
                        if value == "end-" + table:
                            break
                        if not DIGEST.fullmatch(value):
                            raise ValueError("Invalid database row digest")
                        digest.update(bytes.fromhex(value))
                        count += 1
                    else:
                        raise ValueError("Incomplete merchant snapshot")
                    metrics[table] = {"rows": count, "sha256": digest.hexdigest()}
                if proc.stdout.readline() or proc.wait() != 0:
                    raise ValueError("Incomplete merchant snapshot transaction")
            finally:
                if proc.poll() is None:
                    proc.kill()
    return validate({"format": domain, "origin": origin, "tables": metrics},domain)


def validate(value,domain=FORMAT):
    if not isinstance(value, dict) or set(value) != {"format","origin","tables"} or value["format"] != domain:
        raise ValueError("Unsupported merchant witness")
    origin = value["origin"]
    if not isinstance(origin,dict) or set(origin) != {"system_id","database","database_oid","wal_position"}:
        raise ValueError("Invalid witness origin")
    if not all(isinstance(v,str) for v in origin.values()) or not origin["database"] or not LSN.fullmatch(origin["wal_position"]):
        raise ValueError("Invalid witness database or WAL position")
    if not all(re.fullmatch(r"[1-9][0-9]{0,19}",origin[k]) for k in ("system_id","database_oid")):
        raise ValueError("Invalid PostgreSQL system or database identity")
    tables = value["tables"]
    if not isinstance(tables,dict) or set(tables) != set(relations(domain)):
        raise ValueError("Incomplete merchant witness table set")
    for summary in tables.values():
        if (not isinstance(summary,dict) or set(summary) != {"rows","sha256"} or type(summary["rows"]) is not int
                or summary["rows"] < 0 or not isinstance(summary["sha256"],str) or not DIGEST.fullmatch(summary["sha256"])):
            raise ValueError("Invalid merchant witness table summary")
    return value


def unique_fields(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError("Ambiguous merchant witness")
    return result


def run(psql, env, reference, domain=FORMAT):
    expected = None
    if reference is not None:
        descriptor = os.open(reference, os.O_RDONLY | getattr(os, "O_NONBLOCK", 0))
        with os.fdopen(descriptor, "rb") as source:
            if not stat.S_ISREG(os.fstat(source.fileno()).st_mode):
                raise ValueError("A regular witness file is required")
            data = source.read(65537)
        if len(data) > 65536:
            raise ValueError("Oversized merchant witness")
        expected = validate(json.loads(data,object_pairs_hook=unique_fields),domain)
    actual = capture(psql,env,domain)
    if expected is None:
        print(json.dumps(actual,sort_keys=True))
        return 0
    def wal(position):
        high, low = position.split("/")
        return int(high,16) << 32 | int(low,16)
    prior, current = expected["origin"], actual["origin"]
    same = all(prior[k] == current[k] for k in ("system_id","database_oid","database"))
    reached = wal(current["wal_position"]) >= wal(prior["wal_position"])
    differences = [table for table in relations(domain) if expected["tables"][table] != actual["tables"][table]]
    print(json.dumps({"format":domain,"same_database":same,"reached_source_lsn":reached,
                      "checked_tables":len(relations(domain)),"changed_tables":differences},sort_keys=True))
    return 0 if same and reached and not differences else 2
