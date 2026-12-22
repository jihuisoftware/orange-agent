"""Create independent immutable posting examples for the read-only recovery command."""
import json
import subprocess

FIELDS=("reservation_bucket_mismatches","budget_hold_mismatches","quote_or_owner_mismatches","submission_receipt_mismatches",
        "missing_reservations","reservation_posting_mismatches","premature_terminal_postings")

def exercise(sql,operator):
    owner="reconciliation-owner"
    sql(f"""INSERT INTO owners(owner_id) VALUES('{owner}');
        INSERT INTO wallets(owner_id,gift,earned,purchased) VALUES('{owner}',20,20,10);
        INSERT INTO budget_roots(root_budget_id,owner_id,scope_id,limit_amount) VALUES('root','{owner}','scope',100);
        BEGIN; INSERT INTO ledger_transactions(transaction_id,business_key,owner_id) VALUES('opening','opening','{owner}');
        INSERT INTO ledger_entries VALUES('opening','{owner}:gift:available',20),('opening','{owner}:earned:available',20),('opening','{owner}:purchased:available',10),('opening','fixture:funding',-50);COMMIT;""")
    def add(job,bucket,amount,*,actual=None,missing=False,wrong_quote=False):
        actual=actual or bucket
        sql(f"""BEGIN;
           INSERT INTO quotes(quote_id,owner_id,root_budget_id,invocation_id,projection_digest,price_version,max_amount,expires_at)
           VALUES('q-{job}','{owner}','root','i-{job}',repeat('a',64),'price',{amount+int(wrong_quote)},now()+interval '1 hour');
           INSERT INTO jobs(job_id,owner_id,root_budget_id,invocation_id,purpose,quote_id,request_digest,execution_state,reserved,held_gift,held_earned,held_purchased)
           VALUES('{job}','{owner}','root','i-{job}','primary','q-{job}',repeat('b',64),'queued',{amount},{amount if bucket=='gift' else 0},{amount if bucket=='earned' else 0},{amount if bucket=='purchased' else 0});
           INSERT INTO idempotency VALUES('{owner}','submit_job','key-{job}',repeat('b',64),'{job}');
           UPDATE budget_roots SET reserved=reserved+{amount} WHERE root_budget_id='root';COMMIT;""")
        if not missing:
            sql(f"""BEGIN;INSERT INTO ledger_transactions(transaction_id,business_key,owner_id) VALUES('tx-{job}','reserve:{job}','{owner}');
                INSERT INTO ledger_entries VALUES('tx-{job}','{owner}:{actual}:available',-{amount}),('tx-{job}','{owner}:{actual}:reserved',{amount});
                UPDATE wallets SET {actual}={actual}-{amount},reserved_{actual}=reserved_{actual}+{amount} WHERE owner_id='{owner}';COMMIT;""")
    def check(count,**faults):
        result=subprocess.run([*operator,"--include-pending-jobs"],text=True,capture_output=True,timeout=30)
        expected=dict.fromkeys(FIELDS,0);expected.update(faults)
        assert result.returncode==(2 if any(expected.values()) else 0),(result.returncode,result.stdout,result.stderr)
        report=json.loads(result.stdout)
        assert report["pending_jobs"]==dict(observed_pending_jobs=count,**expected),report
        assert report["affected_owners"]==report["unbalanced_transactions"]==0
    check(0)
    add("first","gift",7);add("zero","earned",0)
    sql(f"INSERT INTO idempotency VALUES('{owner}','submit_job','same-request-new-key',repeat('b',64),'first')")
    check(2)
    sql("UPDATE budget_roots SET reserved=8 WHERE root_budget_id='root'")
    check(2,budget_hold_mismatches=1)
    sql("UPDATE budget_roots SET reserved=7 WHERE root_budget_id='root'")
    def rebucket(tx,bucket,hold,n):
        sql(f"""BEGIN;INSERT INTO ledger_transactions(transaction_id,business_key,owner_id) VALUES('{tx}','{tx}','{owner}');
            INSERT INTO ledger_entries VALUES('{tx}','{owner}:{bucket}:available',-({n})),('{tx}','{owner}:{bucket}:{hold}',{n});
            UPDATE wallets SET {bucket}={bucket}-({n}),reserved_{bucket}=reserved_{bucket}+({n}) WHERE owner_id='{owner}';COMMIT;""")
    # A genuine refund hold uses the same wallet column but a separate posting account.
    rebucket("refund","purchased","refund-held",4);check(2)
    # A balanced, unrelated release leaves the original entries intact but no longer backs the Job.
    rebucket("drift","gift","reserved",-1);check(2,reservation_bucket_mismatches=1)
    rebucket("compensate","gift","reserved",1);check(2)
    # Wallet totals still match postings when two Jobs' funding sources are swapped.
    add("wrong-gift","gift",2,actual="earned");add("wrong-earned","earned",2,actual="gift")
    problems=dict(reservation_posting_mismatches=2);check(4,**problems)
    add("missing","gift",0,missing=True,wrong_quote=True)
    problems.update(missing_reservations=1,quote_or_owner_mismatches=1);check(5,**problems)
    sql(f"INSERT INTO idempotency VALUES('{owner}','submit_job','changed-receipt',repeat('c',64),'missing')")
    problems.update(submission_receipt_mismatches=1);check(5,**problems)
    sql(f"""BEGIN; INSERT INTO ledger_transactions(transaction_id,business_key,owner_id) VALUES('early','release:missing','{owner}');
          INSERT INTO ledger_entries VALUES('early','fixture:first',0),('early','fixture:other',0);COMMIT;""")
    problems.update(premature_terminal_postings=1);check(5,**problems);check(5,**problems)
    add("purchased","purchased",2)
    check(6,**problems)
    old=json.loads(subprocess.check_output(operator))
    assert "pending_jobs" not in old and old["affected_owners"]==0
    print("PASS six pending Jobs, zero hold, separate refund hold, lost reserve coverage with balanced wallets, duplicate valid receipt, seven independent mismatch classes, swapped original funding buckets despite balanced wallets, repeatable read-only results and legacy output")
