"""Prove that a read-only witness notices equal-total drift, source substitution and truncated input."""
import copy
import json
import subprocess


def exercise(sql, operator, folder):
    reference = folder / "fenced-source.json"
    def run(*args, code=0):
        reply = subprocess.run([*operator,*args],text=True,capture_output=True,timeout=30)
        assert reply.returncode == code,(reply.returncode,reply.stdout,reply.stderr)
        return json.loads(reply.stdout) if reply.stdout else None

    sql("""INSERT INTO owners(owner_id) SELECT 'witness-'||n FROM generate_series(1,601) n;
        INSERT INTO wallets(owner_id,gift) SELECT owner_id,7 FROM owners WHERE owner_id LIKE 'witness-%'""")
    source = run("--capture-merchant-witness")
    assert source["tables"]["wallets"]["rows"] == 601
    assert len(source["tables"]) == 19
    def verify(expected, code):
        reference.write_text(json.dumps(expected))
        return run("--compare-merchant-witness",str(reference),code=code)
    good=verify(source,0)
    assert good["same_database"] and good["reached_source_lsn"] and not good["changed_tables"]
    sql("""UPDATE wallets SET gift=CASE owner_id WHEN 'witness-1' THEN 6 ELSE 8 END
           WHERE owner_id IN ('witness-1','witness-600')""")
    changed=verify(source,2)
    assert changed["changed_tables"] == ["wallets"]
    assert sql("SELECT sum(gift) FROM wallets") == str(7*601)
    sql("UPDATE wallets SET gift=7 WHERE owner_id IN ('witness-1','witness-600')")
    assert verify(source,0)==good
    wrong=copy.deepcopy(source)
    wrong["origin"]["database_oid"]=str(int(wrong["origin"]["database_oid"])+1)
    assert not verify(wrong,2)["same_database"]
    ahead=copy.deepcopy(source)
    ahead["origin"]["wal_position"]="FFFFFFFF/FFFFFFFF"
    assert not verify(ahead,2)["reached_source_lsn"]
    truncated=copy.deepcopy(source)
    del truncated["tables"]["ledger_entries"]
    assert verify(truncated,1) is None
    reference.write_text(json.dumps(source).replace('"format":','"format":"untrusted","format":',1))
    assert run("--compare-merchant-witness",str(reference),code=1) is None
    # Make one table inaccessible after the earlier tables would have produced output.
    sql("ALTER TABLE test_spend_policy_fences RENAME TO withheld_fence")
    assert run("--capture-merchant-witness",code=1) is None
    print("PASS 601 rows across cursor batches, equal-total wallet drift, restored witness, wrong database, ahead-of-replay position, incomplete/duplicate fields and zero partial output on query failure")
