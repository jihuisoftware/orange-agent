"""Check the production read query against isolated reporting rows only.
These cases do not execute a release, an approval, or any other product write.
"""
from pathlib import Path

QUERY=Path(__file__).resolve().parents[2]/"services/control-plane/src/auth/supply/statement.sql"


def projections(sql):
    # Every relation used below is temporary. The caller already created a
    # private database, and ROLLBACK discards the fixtures on this connection.
    fixtures="""
    BEGIN;
    CREATE TEMP TABLE wallets(owner_id text,earned bigint,pending_earned bigint,reserved_earned bigint);
    CREATE TEMP TABLE personal_supply_entries(job_id text,owner_id text,user_id text,recorded_at timestamptz,
        reference uuid,modality text,category text);
    CREATE TEMP TABLE jobs(job_id text,execution_state text,settlement_state text,charge bigint);
    CREATE TEMP TABLE job_settlements(job_id text,charge bigint,provider_owner_id text,provider_pending bigint,transaction_id text);
    CREATE TEMP TABLE metering_receipts(job_id text,state text,transaction_id text);
    CREATE TEMP TABLE job_cleanup_releases(job_id text,released bigint);
    ALTER TABLE pg_temp.jobs ADD COLUMN reserved bigint DEFAULT 12;
    CREATE TEMP TABLE job_response_commits(job_id text);
    CREATE TEMP TABLE provider_earning_origins(job_id text,provider_owner text,source_transaction text,eligible_at timestamptz,units bigint);
    CREATE TEMP TABLE provider_earning_releases(job_id text,released_at timestamptz,transaction_id text);
    CREATE TEMP TABLE ledger_entries(transaction_id text,account text,amount bigint);
    INSERT INTO pg_temp.wallets VALUES('supplier',7,98,23);
    INSERT INTO pg_temp.personal_supply_entries VALUES('order','supplier','person',now()-interval '2 days',gen_random_uuid(),'text','delivered');
    INSERT INTO pg_temp.jobs(job_id,execution_state,settlement_state,charge) VALUES('order','succeeded','settled',122);
    INSERT INTO pg_temp.job_settlements VALUES('order',122,'supplier',98,'posted');
    INSERT INTO pg_temp.metering_receipts VALUES('order','posted','posted');
    INSERT INTO pg_temp.provider_earning_origins VALUES('order','supplier','posted',now()-interval '1 day',98);
    INSERT INTO pg_temp.ledger_entries VALUES('posted','supplier:earned:pending',98);
    """
    reads="""
    EXECUTE statement_view('supplier','person','all',NULL);
    INSERT INTO pg_temp.provider_earning_releases VALUES('order',now(),'released');
    EXECUTE statement_view('supplier','person','all',NULL);
    INSERT INTO pg_temp.ledger_entries VALUES('released','supplier:earned:available',98);
    EXECUTE statement_view('supplier','person','all',NULL);
    INSERT INTO pg_temp.ledger_entries VALUES('released','supplier:earned:pending',-98);
    UPDATE pg_temp.wallets SET pending_earned=0;
    EXECUTE statement_view('supplier','person','all',NULL);
    UPDATE pg_temp.jobs SET settlement_state='reversed';
    EXECUTE statement_view('supplier','person','all',NULL);
    UPDATE pg_temp.jobs SET settlement_state='settled';
    UPDATE pg_temp.job_settlements SET provider_owner_id='different';
    EXECUTE statement_view('supplier','person','all',NULL);
    ROLLBACK;
    """
    rows=sql(fixtures+"PREPARE statement_view(text,text,text,text) AS "+QUERY.read_text()+";"+reads).splitlines()
    records=[line.split("|") for line in rows]
    assert [r[-1] for r in records]==["review","unconfirmed","unconfirmed","available","reversed","unconfirmed"]
    assert all(r[0]=="7" and r[2]=="23" for r in records)
    assert records[0][1]=="98" and records[3][1]=="0"
    print("PASS isolated SQL projection: maturity, missing and one-sided posting, release, reversal and wrong recipient; no approval exercised",flush=True)
