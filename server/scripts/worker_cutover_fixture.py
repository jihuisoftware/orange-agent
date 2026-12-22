"""Check the bundled Worker cutover report on disposable, fully migrated PostgreSQL."""
import json
import subprocess


def exercise(sql, operator):
    def check(**expected):
        result = subprocess.run([*operator, "--worker-cutover"], capture_output=True, text=True, timeout=15)
        assert result.returncode == (2 if expected else 0), (result.returncode, result.stdout, result.stderr)
        report = json.loads(result.stdout)
        assert not report["affected_owners"] and not report["unbalanced_transactions"]
        assert not any(v for k, v in report["pending_jobs"].items() if k != "observed_pending_jobs")
        assert {k: v for k, v in report["worker_cutover"].items() if v} == expected

    check()
    sql("""BEGIN;
        INSERT INTO owners(owner_id) VALUES('provider');
        INSERT INTO users(user_id,issuer,subject,personal_owner_id) VALUES('user','test','subject','provider');
        INSERT INTO nodes(node_id,owner_id,environment,region_id,state) VALUES('node','provider','dev','local','offline');
        INSERT INTO worker_credentials(certificate_sha256,node_id,enrollment_user_id,not_before,expires_at)
            VALUES(repeat('a',64),'node','user',now()-interval '1 hour',now()+interval '1 hour');
        INSERT INTO worker_sessions(node_id,gateway_instance_id,connection_epoch,session_id,certificate_sha256,capabilities_digest,last_seen_at,expires_at)
            VALUES('node','gateway',1,'session',repeat('a',64),repeat('a',64),now(),now()+interval '1 hour');
        INSERT INTO budget_roots(root_budget_id,owner_id,scope_id,limit_amount) VALUES('root','provider','scope',0);
        INSERT INTO wallets(owner_id) VALUES('provider');
        COMMIT;""")

    def new_job(job):
        # Only fixed fixture names are used inside this disposable database.
        sql(f"""BEGIN;
            INSERT INTO quotes(quote_id,owner_id,root_budget_id,invocation_id,projection_digest,price_version,max_amount,expires_at)
                VALUES('q-{job}','provider','root','i-{job}',repeat('b',64),'price',0,now()+interval '1 hour');
            INSERT INTO jobs(job_id,owner_id,root_budget_id,invocation_id,purpose,quote_id,request_digest,execution_state,reserved,held_gift,held_earned,held_purchased)
                VALUES('{job}','provider','root','i-{job}','primary','q-{job}',repeat('b',64),'queued',0,0,0,0);
            INSERT INTO idempotency VALUES('provider','submit_job','key-{job}',repeat('b',64),'{job}');
            INSERT INTO ledger_transactions(transaction_id,business_key,owner_id) VALUES('tx-{job}','reserve:{job}','provider');
            INSERT INTO ledger_entries VALUES('tx-{job}','provider:gift:available',0),('tx-{job}','provider:gift:reserved',0);
            INSERT INTO worker_execution_attempts(attempt_id,job_id,command_id,node_id,session_id,connection_epoch,policy_generation,
                lease_id,lease_expires_at,ack_deadline,payload_digest,assignment)
                VALUES('{job}','{job}','cmd-{job}','node','session',1,0,'lease-{job}',now()-interval '1 hour',now()-interval '2 hours',repeat('a',64),'');
            COMMIT;""")

    check(live_sessions=1)
    sql("UPDATE worker_sessions SET expires_at=now()-interval '1 minute'")
    new_job("attempt")
    check(offered_attempts=1)
    sql("""UPDATE worker_execution_attempts SET state='started',ack_digest=repeat('b',64),execution_journal_id='journal',
        broker_grant_id='grant',broker_epoch=1,slot_generation=1;""")
    check(started_attempts=1)
    sql("UPDATE worker_execution_attempts SET state='unknown'")
    check(unknown_attempts=1)
    sql("UPDATE worker_execution_attempts SET state='closed'")
    check(unconfirmed_closures=1)
    sql("""INSERT INTO worker_cpu_cleanup_receipts(attempt_id,job_id,node_id,model_instance_id,request_digest,receipt_id,receipt,evidence)
           VALUES('attempt','attempt','node','instance',repeat('a',64),'receipt','','{}');""")
    check(unconfirmed_closures=1)
    sql("INSERT INTO worker_execution_events(event_id,attempt_id,kind) VALUES('clean','attempt','cpu.cleanup_confirmed'),('started','attempt','start.granted')")
    check()
    sql("""INSERT INTO artifact_capacity(root_id,byte_limit,record_limit) VALUES('root',100,4);
        INSERT INTO artifacts(artifact_id,version_id,root_id,owner_id,creator_id,sha256,size_bytes,media_type)
            VALUES('a','v','root','provider','user',repeat('a',64),1,'text/plain');
        INSERT INTO worker_input_download_grants VALUES('attempt','a','v','session','node',repeat('a',64),'cmd-attempt','lease-attempt',1,1,'v',
             floor(extract(epoch FROM now()))::bigint+600);""")
    check(unexpired_input_download_grants=1)
    new_job("second")
    sql("UPDATE worker_execution_attempts SET state='rejected',ack_digest=repeat('b',64) WHERE attempt_id='second'")
    check(unexpired_input_download_grants=1, unconfirmed_rejections=1)
    sql("INSERT INTO worker_execution_events(event_id,attempt_id,kind) VALUES('rejection','second','assignment.rejected')")
    check(unexpired_input_download_grants=1)
    sql("INSERT INTO worker_execution_events(event_id,attempt_id,kind) VALUES('conflict','second','start.granted')")
    check(unexpired_input_download_grants=1, unconfirmed_rejections=1)
    assert "worker_cutover" not in json.loads(subprocess.check_output([*operator, "--include-pending-jobs"]))
    print("PASS actual PG: live session, three unresolved states after expiry, terminal evidence, conflicting start, outstanding signed input cutoff and legacy mode")
