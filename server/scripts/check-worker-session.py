#!/usr/bin/env python3
"""Actual localhost mTLS/gRPC and PostgreSQL. Ephemeral test CA, no public enrollment."""
import os
import json
import re
import sys
from pathlib import Path
from worker_fixture_build import CAPACITY_FEATURE,worker_tests,worker_gateway
import secrets
import shutil
import subprocess
import tempfile
ROOT=Path(__file__).resolve().parents[1]
rustup=shutil.which('rustup') or '/opt/homebrew/opt/rustup/bin/rustup'
cargo=Path(subprocess.check_output([rustup,'which','--toolchain','stable','cargo'],text=True).strip())
environment=os.environ.copy();environment.setdefault("RUST_TEST_THREADS","2");environment['PATH']=str(cargo.parent)+os.pathsep+environment.get('PATH','')
if environment.get('ORANGE_JOB_QUERY_TESTS') and any(environment.get(flag) for flag in ['ORANGE_WITHDRAW_TESTS','ORANGE_REAL_WORKER_PROFILE','ORANGE_WEB_COMPUTE_TESTS','ORANGE_WORKER_HOST_TESTS','ORANGE_PRICED_WORKER_TESTS','ORANGE_WORKER_OUTPUT_TESTS','ORANGE_WORKER_RENEWAL_TESTS','ORANGE_CLEANUP_PROTOCOL_TESTS','ORANGE_CLEANUP_REAL_TESTS','ORANGE_CANCEL_PROTOCOL_TESTS','ORANGE_CANCEL_REAL_TESTS']):
    raise SystemExit('Job metadata checks cannot be combined with another Worker test selector')
if environment.get('ORANGE_QUEUE_EXPIRY_TESTS') and any(environment.get(flag) for flag in ['ORANGE_WITHDRAW_TESTS','ORANGE_JOB_QUERY_TESTS','ORANGE_REAL_WORKER_PROFILE','ORANGE_WEB_COMPUTE_TESTS','ORANGE_WORKER_HOST_TESTS','ORANGE_PRICED_WORKER_TESTS','ORANGE_WORKER_OUTPUT_TESTS','ORANGE_WORKER_RENEWAL_TESTS','ORANGE_CLEANUP_PROTOCOL_TESTS','ORANGE_CLEANUP_REAL_TESTS','ORANGE_CANCEL_PROTOCOL_TESTS','ORANGE_CANCEL_REAL_TESTS']):
    raise SystemExit('Queue-expiration acceptance cannot be combined with another Worker selector')
if environment.get('ORANGE_WEB_COMPUTE_TESTS') and not environment.get('ORANGE_REAL_WORKER_PROFILE'):
    raise SystemExit('Browser/model acceptance requires the actual pinned model profile')
if not environment.get('ORANGE_TEST_DATABASE_URL'):
    from owned_postgres import database
    source=Path(environment.get('ORANGE_TEST_DATABASE_URL_FILE',ROOT/'.local/database-url'))
    with database(source,'orange_worker_suite_') as (_,url):
        result=subprocess.run([sys.executable,__file__,*sys.argv[1:]],cwd=ROOT,
                              env=dict(environment,ORANGE_TEST_DATABASE_URL=url))
    raise SystemExit(result.returncode)
openssl='/opt/homebrew/opt/openssl@3/bin/openssl'
if not Path(openssl).is_file():
    openssl=shutil.which('openssl')
if not openssl:raise SystemExit('OpenSSL required for isolated test certificates')
with tempfile.TemporaryDirectory(prefix='orange-worker-mtls-') as directory:
    private=Path(directory);private.chmod(0o700)
    def command(*arguments):
        subprocess.run([openssl,*arguments],cwd=private,stdout=subprocess.DEVNULL,stderr=subprocess.PIPE,check=True)
    for ca in ['ca','other-ca']:
        command('req','-x509','-newkey','ec','-pkeyopt','ec_paramgen_curve:P-256','-nodes','-batch','-days','1','-subj','/CN=Orange-'+ca,'-keyout',ca+'.key','-out',ca+'.pem','-addext','basicConstraints=critical,CA:TRUE','-addext','keyUsage=critical,keyCertSign,cRLSign')
    for name in ['client-zz','server','client-a','client-b','client-c','client-d','client-e','client-f','client-g','client-h','client-i','client-j','client-k','client-l','client-m','client-n','client-o','client-p','client-q','client-r','client-s','client-t','client-u','client-v','client-w','client-x','client-y','client-z','client-aa','client-ab','client-ac','client-ad','client-ae','client-af','client-ag','client-ah','client-ai','client-aj','client-ak','client-al','client-am','client-an','client-ao','client-ap','client-aq','client-ar','client-as','client-at','client-au','client-av','client-aw','client-ax','client-ay','client-az','client-ba','client-bb','client-bc','client-bd','client-be','client-bf','client-bg','client-bh','client-bi','client-bj','client-bk','client-bl','client-bm','client-bn','client-bo','client-bp','client-bq','client-br','client-bs','client-bt','client-bu','client-bv','client-bw','client-bx','client-by','client-bz','client-ca','client-cb','client-cc','client-cd','client-ce','client-cf','client-cg','client-ch','client-ci','client-cj','client-ck','client-cl','client-cm','client-cn','client-co','client-cp','client-cq','client-cr','client-cs','client-ct','client-cu','client-cv','client-cw','client-cx','client-cy','client-da','client-db','client-dc','client-dd','client-de','client-df','client-dg','client-dh','client-di','client-dj','client-dk','client-dl','client-dm','client-dn','client-do','client-dp','client-dq','client-dr','client-ds','client-dt','client-du','client-dv','client-dw','client-dx','client-ea','client-eb','client-ec','client-ed','client-ee','client-ef','client-eg','client-eh','client-ei','client-ej','client-ek','client-el','unregistered','client-serialization','client-cancel-serialization','client-purpose-host','wrong-ca','client-quarantined-heartbeat','client-history-submitter','client-history-other','client-history-socket','client-typed-job','client-job-revision','client-browser-version-personal','client-browser-version-team','client-hello-matrix','client-unregistered-hello','client-unavailable-renewal','client-isolation-first','client-isolation-other','client-isolation-wait','client-dispatch-shared','client-dispatch-first','client-dispatch-second','client-output-quota','client-upload-snapshot','client-admin-capacity-live','client-admin-capacity-lost','client-budget-root-close']:
        command('req','-new','-newkey','ec','-pkeyopt','ec_paramgen_curve:P-256','-nodes','-batch','-subj','/CN=orange-'+name,'-keyout',name+'.key','-out',name+'.csr')
        extensions='basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage='+('serverAuth' if name=='server' else 'clientAuth')+'\n'
        if name=='server':extensions+='subjectAltName=DNS:localhost,IP:127.0.0.1\n'
        (private/'leaf.ext').write_text(extensions)
        ca='other-ca' if name=='wrong-ca' else 'ca'
        command('x509','-req','-in',name+'.csr','-CA',ca+'.pem','-CAkey',ca+'.key','-set_serial',str(secrets.randbits(128)+1),'-days','1','-extfile','leaf.ext','-out',name+'.pem')
        command('x509','-in',name+'.pem','-outform','DER','-out',name+'.der')
    for file in private.iterdir():file.chmod(0o600)
    if environment.get("ORANGE_TRANSCRIPTION_OBSERVATION_TESTS") or (environment.get("ORANGE_AUDIO_GRANT_TESTS") and not environment.get("ORANGE_SIX_JOURNEY_TEST")):
        from historical_worker_gateway import prepare
        version=50 if environment.get("ORANGE_TRANSCRIPTION_OBSERVATION_TESTS") else 51
        environment["ORANGE_HISTORICAL_GATEWAY_"+str(version)]=str(prepare(ROOT,version))

    environment['ORANGE_WORKER_TLS_DIR']=str(private)
    environment.setdefault('ORANGE_TEST_USER_CONFIG_FILE',str(ROOT/'.local/identity/user-config.json'))
    # Financial recovery uses a second, independently configured Admin identity in the same development deployment.
    environment.setdefault('ORANGE_TEST_OIDC_CONFIG_FILE',str(Path(environment['ORANGE_TEST_USER_CONFIG_FILE']).with_name('admin-config.json')))
    if environment.get('ORANGE_TEST_ISOLATION_PACKAGE_BIN') or environment.get('ORANGE_PLACEMENT_BIN'):
        host=environment.get('ORANGE_TEST_ISOLATION_PACKAGE_BIN') and environment.get('ORANGE_WORKER_HOST_TESTS')
        placement=environment.get('ORANGE_PLACEMENT_BIN') and environment.get('ORANGE_TEXT_PLACEMENT_TEST')
        closure=environment.get('ORANGE_TEST_ISOLATION_PACKAGE_BIN') and environment.get('ORANGE_BUDGET_CLOSE_MODEL') and environment.get('ORANGE_CANCEL_REAL_TESTS')
        personal = environment.get('ORANGE_TEST_ISOLATION_PACKAGE_BIN') and environment.get('ORANGE_PERSONAL_COMPUTE_TEST') and environment.get('ORANGE_TEXT_JOURNEY_TEST')
        interrupt=environment.get('ORANGE_TEST_ISOLATION_PACKAGE_BIN') and environment.get("ORANGE_PERSONAL_INTERRUPT_TEST") and environment.get("ORANGE_PRICED_WORKER_TESTS")
        if not (host or placement or closure or personal or interrupt) or not environment.get('ORANGE_REAL_WORKER_PROFILE'):
            raise ValueError('The extracted binary selector requires the full host suite')
        bin_dir=Path(environment.get('ORANGE_TEST_ISOLATION_PACKAGE_BIN') or environment['ORANGE_PLACEMENT_BIN']).resolve(strict=True)
        for name,var in [('orange-worker','ORANGE_WORKER_BINARY'),('orange-user-api','ORANGE_USER_API_BINARY')]:
            exe=bin_dir/name
            if not exe.is_file() or exe.is_symlink() or not os.access(exe,os.X_OK):
                raise ValueError('Missing installed program: '+name)
            environment[var]=str(exe)
    elif environment.get('ORANGE_REAL_WORKER_PROFILE') and not environment.get('ORANGE_PERSONAL_ORDER_TEST'):
        subprocess.run([str(cargo),'build','-p','orange-worker','--bin','orange-worker','--locked'],cwd=ROOT,env=environment,check=True)
        if environment.get('CARGO_BUILD_TARGET'):raise SystemExit('Actual Worker process tests require a native host build')
        metadata=json.loads(subprocess.check_output([str(cargo),'metadata','--no-deps','--format-version','1','--locked'],cwd=ROOT,env=environment,text=True))
        environment['ORANGE_WORKER_BINARY']=str(Path(metadata['target_directory'])/'debug/orange-worker')
        if environment.get('ORANGE_WORKER_HOST_TESTS') or environment.get('ORANGE_PRICED_WORKER_TESTS'):
            subprocess.run([str(cargo),'build','-p','orange-control-plane','--bin','orange-user-api','--locked'],cwd=ROOT,env=environment,check=True)
            environment['ORANGE_USER_API_BINARY']=str(Path(metadata['target_directory'])/'debug/orange-user-api')
    if environment.get('ORANGE_QUEUE_EXPIRY_TESTS'):
        subprocess.run([str(cargo),'build','-p','orange-control-plane','--bin','orange-user-api','--locked'],cwd=ROOT,env=environment,check=True)
        if environment.get('CARGO_BUILD_TARGET'):raise SystemExit('Actual API maintenance test requires a native build')
        metadata=json.loads(subprocess.check_output([str(cargo),'metadata','--no-deps','--format-version','1','--locked'],cwd=ROOT,env=environment,text=True))
        environment['ORANGE_USER_API_BINARY']=str(Path(metadata['target_directory'])/'debug/orange-user-api')
    features='queue-expiry-tests' if environment.get('ORANGE_QUEUE_EXPIRY_TESTS') else ('web-compute-tests' if environment.get('ORANGE_WEB_COMPUTE_TESTS') else ('real-worker-tests' if environment.get('ORANGE_REAL_WORKER_PROFILE') else 'integration-tests'))
    if environment.get('ORANGE_INFERENCE_PRICING_TEST'):
        features='processing-domain-pricing-tests'
    elif environment.get('ORANGE_INFERENCE_DOMAIN_TEST'):
        features='processing-domain-tests'
    elif environment.get('ORANGE_TEXT_PLACEMENT_TEST'):
        features='placement-tests'
    elif (environment.get('ORANGE_FAIR_DISPATCH_TEST') or environment.get('ORANGE_BUYER_DISPATCH_TEST') or environment.get('ORANGE_MODEL_EXECUTION_LIMIT_TEST')):
        features='fair-dispatch-tests'
    elif environment.get('ORANGE_BUDGET_CLOSURE_TEST'):
        features='budget-closure-tests'
    elif environment.get('ORANGE_ADMIN_NODE_CAPACITY_TEST'):
        features=CAPACITY_FEATURE
    elif environment.get('ORANGE_SCOPED_OUTPUT_TEST'):
        features='scoped-upload-tests'
    elif environment.get('ORANGE_OWNED_ATTEMPTS_TEST'):
        features='attempt-history-tests'
    elif environment.get('ORANGE_PRESTART_RETRY_TEST'):
        features='prestart-retry-tests'
    elif environment.get('ORANGE_TEXT_JOURNEY_TEST'):
        features='text-journey-tests'
    elif environment.get('ORANGE_AUDIO_GRANT_TESTS'):
        features='transcription-input-tests'
    elif environment.get('ORANGE_TRANSCRIPTION_OBSERVATION_TESTS'):
        features='transcription-observation-tests'
    if environment.get("ORANGE_JOB_REVISION_BROWSER_TEST"): features="job-revision-browser-tests"
    if environment.get('ORANGE_SUBMIT_CRASH_TEST'):features='submit-crash-tests'
    command=worker_tests(cargo,features)
    historical_only=environment.get("ORANGE_TEST_HISTORICAL_SCHEMA_ONLY")
    if environment.get("ORANGE_PERSONAL_ORDER_TEST"):
        if not environment.get("ORANGE_REAL_WORKER_PROFILE") or features!="real-worker-tests":
            raise ValueError("Personal orders require a pinned CPU meter")
        selector={"gpu":"personal_order::gpu::one_gpu_order",
                  "regions":"personal_order::regions::outage",
                  "pricing":"personal_order::rate_bands::price_switch",
                  "competition":"personal_order::last_slot::race_last_slot",
                  "free":"personal_order::free_order",
                  "voucher":"personal_order::first_order::usd_voucher_order",
                  "first":"personal_order::first_order::zero_balance_purchase",
                  "selection":"personal_order::selected_order",
                  "directory":"personal_order::personal_directory_visibility",
                  "trial":"personal_order::invited_only_reservations_and_recovery",
                  "1":"personal_order::review_requires_exact_funding_and_atomic_input",
                  "stream":"personal_stream::temporary_prefix_is_fenced_and_never_committed_by_the_preview",
                  "cancel":"personal_cancel::approved_pair_only_and_exactly_once",
                  "result":"personal_result::only_current_personal_grant_can_read_approved_commit"}
        command+=["input_cases::cpu_cases::pricing_cases::"+selector[environment["ORANGE_PERSONAL_ORDER_TEST"]],"--","--exact","--nocapture"]
        if environment["ORANGE_PERSONAL_ORDER_TEST"]=="voucher":command.append("--ignored")
    elif environment.get('ORANGE_OBSERVED_MARKET_QUOTE_TEST'):
        command+=['input_cases::cpu_cases::pricing_cases::placement_cases::observed_market_quote_rechecks_after_metering_and_recovers_original_receipt','--','--exact','--nocapture']
    elif environment.get('ORANGE_OWNER_MARKET_TEST'):
        command+=['input_cases::cpu_cases::pricing_cases::placement_cases::scoped_market_uses_team_domains_and_rechecks_membership_without_reserving_funds','--','--exact','--nocapture']
    elif environment.get('ORANGE_INFERENCE_PRICING_TEST'):
        command+=['input_cases::cpu_cases::pricing_cases::placement_cases::authenticated_capacity_and_metered_quote_require_the_same_approved_site','--','--exact','--nocapture']
    elif environment.get('ORANGE_INFERENCE_DOMAIN_TEST'):
        command+=['processing_domains::reviewed_recipient_is_rechecked_before_original_or_duplicate_start_grant','--','--exact','--nocapture']
    elif historical_only:
        cases={"50":("ORANGE_TRANSCRIPTION_OBSERVATION_TESTS","transcription_observation::populated_schema_50_keeps_its_live_worker_and_does_not_invent_observations"),
               "51":("ORANGE_AUDIO_GRANT_TESTS","transcription_input::live_legacy_input_session_survives_upgrade_and_audio_negotiation_cannot_be_inherited")}
        if historical_only not in cases or not environment.get(cases[historical_only][0]):raise ValueError("Wrong historic schema selector")
        command += [cases[historical_only][1],"--","--exact"]
    elif environment.get('ORANGE_TEXT_PLACEMENT_TEST'):
        command+=['pricing_cases::placement_cases::','--','--test-threads=1','--nocapture']
    elif environment.get('ORANGE_MODEL_EXECUTION_LIMIT_TEST'):
        command+=['input_cases::model_execution_limits::','--','--test-threads=1','--nocapture']
    elif environment.get('ORANGE_BUYER_DISPATCH_TEST') and environment.get('ORANGE_INPUT_DISPATCH_TEST'):
        command+=['input_cases::current_input_dispatch::','--','--test-threads=1','--nocapture']
    elif environment.get('ORANGE_BUYER_DISPATCH_TEST'):
        command+=['input_cases::buyer_dispatch::','--','--test-threads=1','--nocapture']
    elif environment.get('ORANGE_FAIR_DISPATCH_TEST'):
        command+=['fair_dispatch::','--','--test-threads=1','--nocapture']
    elif environment.get('ORANGE_BUDGET_CLOSURE_TEST'):
        command+=['input_cases::cancel_cases::root_closure_survives_restart_until_original_worker_cleanup','--','--exact','--nocapture']
    elif environment.get('ORANGE_ADMIN_NODE_CAPACITY_TEST'):
        command+=['input_cases::output_cases::admin_observes_real_node_state_without_elevating_control','--','--exact','--nocapture']
    elif environment.get('ORANGE_SCOPED_OUTPUT_TEST'):
        command+=['input_cases::output_cases::scoped_upload_','--','--test-threads=1','--nocapture']
    elif environment.get('ORANGE_OWNED_ATTEMPTS_TEST'):
        command+=['input_cases::attempt_history::three_real_offers_remain_scoped_after_reconnect_deletion_and_membership_revocation','--','--exact','--nocapture']
    elif environment.get('ORANGE_PRESTART_RETRY_TEST'):
        command+=['prestart_retry::','--','--test-threads=1','--nocapture']
    elif environment.get('ORANGE_PERSONAL_COMPUTE_TEST'):
        command+=['transcription_input::personal_accounts_trade_compute_in_both_directions','--','--exact','--nocapture']
    elif environment.get('ORANGE_TEXT_JOURNEY_TEST'):
        command+=['transcription_input::two_text_orders_bind_same_people_to_six_product_journeys','--','--exact','--nocapture']
    elif environment.get("ORANGE_SUBMIT_CRASH_TEST"):
        command+=["input_cases::withdrawals::submit_crash::terminated_submit_transactions_and_a_lost_http_reply_preserve_one_reservation","--","--exact","--nocapture"]
    elif environment.get("ORANGE_SUBMIT_ROLLBACK_TEST"):
        command+=["input_cases::withdrawals::transient_submit_conflicts_replay_only_confirmed_rollbacks_under_one_key","--","--exact"]
    elif environment.get("ORANGE_PEER_PURPOSE_TESTS"):
        command+=["absent_foreign_and_unregistered_certificates_never_claim_session","--","--exact"]
    elif environment.get('ORANGE_ISOLATION_REPORT_TESTS'):
        command+=['isolation_observations::','--','--test-threads=1']
    elif environment.get('ORANGE_CAPABILITY_OFFER_TEST'):
        command+=['rejected_capability_offers_do_not_rotate_the_current_device_session','--','--exact']
    elif environment.get('ORANGE_REAL_WORKER_PROFILE') and environment.get('ORANGE_UNAVAILABLE_RENEWAL_TEST'):
        command+=['actual_lost_renewal_response_stops_owned_cpu_before_any_result_is_published']
    elif environment.get('ORANGE_INCIDENT_SOURCE_DRILL'):
        command+=['execution_cases::execution_lost_start_reply_and_reconnect_never_replay_or_release','--','--exact']
    elif environment.get('ORANGE_EXECUTION_BARRIER_TESTS'):
        command+=['execution_cases::','--','--test-threads=1']
    elif environment.get('ORANGE_JOB_SOCKET_TEST'):
        command+=['input_cases::socket_cases::','--','--test-threads=1']
    elif environment.get('ORANGE_JOB_HISTORY_TEST'):
        command+=['input_cases::history_cases::','--','--test-threads=1']
    elif environment.get('ORANGE_EXPIRED_ATTEMPT_TEST'):
        command+=['execution_heartbeat_does_not_renew_and_expired_start_cannot_be_retrieved']
    elif environment.get('ORANGE_JOB_REVISION_BROWSER_TEST'):
        command+=['input_cases::cancel_cases::browsers_review_personal_and_organization_job_versions_before_cancelling','--','--exact','--nocapture']
    elif environment.get('ORANGE_QUARANTINE_HEARTBEAT_TEST'):
        command+=['ordinary_authenticated_heartbeat_preserves_quarantine_and_cannot_recreate_execution','--','--exact']
    elif environment.get("ORANGE_TEST_INSTALLED_VERSIONED_CPU"):
        if not all(environment.get(key) for key in ("ORANGE_TEST_ISOLATION_PACKAGE_BIN","ORANGE_TEST_WORKER_VERSIONED_CONFIG","ORANGE_REAL_WORKER_PROFILE","ORANGE_WORKER_HOST_TESTS")):
            raise ValueError("Versioned CPU delivery requires packaged binaries, a real CPU profile and versioned storage")
        command+=["input_cases::cpu_cases::host_cases::actual_user_api_and_output_gateway_share_one_writer_for_real_worker_delivery","--","--exact","--nocapture"]
    elif environment.get('ORANGE_DIAGNOSTIC_CORRELATION_TEST') or environment.get('ORANGE_TEST_WORKER_VERSIONED_CONFIG'):
        command+=['input_cases::exact_customer_input_requires_start_and_rechecks_deletion_on_real_mtls','--','--exact','--nocapture']
    elif environment.get('ORANGE_AUDIO_GRANT_TESTS'):
        if environment.get('ORANGE_SIX_JOURNEY_TEST'):command+=['transcription_input::one_no_gpu_account_traverses_consumption_supply_team_privacy_purchase_and_refund','--','--exact','--test-threads=1']
        else:command+=['transcription_input::','--','--test-threads=1']
    elif environment.get('ORANGE_TRANSCRIPTION_OBSERVATION_TESTS'):
        command+=['transcription_observation::','--','--test-threads=1']
    elif environment.get('ORANGE_REAL_WORKER_PROFILE'):
        if environment.get('ORANGE_WEB_COMPUTE_TESTS'):command+=['input_cases::cpu_cases::pricing_cases::browser_cases','--','--test-threads=1']
        elif environment.get('ORANGE_PERSONAL_INTERRUPT_TEST'):command+=['input_cases::cpu_cases::pricing_cases::interrupt_real::','--','--test-threads=1','--nocapture']
        elif environment.get('ORANGE_CANCEL_REAL_TESTS'):command+=['input_cases::cpu_cases::pricing_cases::cancel_real','--','--test-threads=1']
        elif environment.get('ORANGE_CLEANUP_REAL_TESTS'):command+=['input_cases::cpu_cases::pricing_cases::cleanup_real','--','--test-threads=1']
        elif environment.get('ORANGE_SUPPLIER_RATE_TEST') and environment.get('ORANGE_PRICED_WORKER_TESTS'):
            command+=['input_cases::cpu_cases::pricing_cases::provider_floors::owner_floor_fences_unstarted_jobs_preserves_original_quotes_and_never_reprices_running_work','--','--exact','--test-threads=1','--nocapture']
        elif environment.get('ORANGE_QUOTE_LINE_ITEM_TEST') and environment.get('ORANGE_PRICED_WORKER_TESTS'):
            command+=['input_cases::cpu_cases::pricing_cases::original_quote_funding_tracks_other_reservations_without_spending','--','--exact','--test-threads=1','--nocapture']
        elif environment.get('ORANGE_PRICED_WORKER_TESTS'):command+=['input_cases::cpu_cases::pricing_cases','--','--test-threads=1','--skip','input_cases::cpu_cases::pricing_cases::cleanup_real','--skip','input_cases::cpu_cases::pricing_cases::cancel_real']
        elif environment.get('ORANGE_WORKER_HOST_TESTS'):command+=['input_cases::cpu_cases::host_cases','--','--test-threads=1']
        else:command+=['input_cases::cpu_cases','--','--test-threads=1','--skip','input_cases::cpu_cases::host_cases','--skip','input_cases::cpu_cases::pricing_cases']
    elif environment.get('ORANGE_QUEUE_EXPIRY_TESTS'):command+=['input_cases::queue_expiry','--','--test-threads=1']
    elif environment.get('ORANGE_WITHDRAW_TESTS'):command+=['input_cases::withdrawals','--','--test-threads=1']
    elif environment.get('ORANGE_JOB_QUERY_TESTS'):command+=['input_cases::job_queries','--','--test-threads=1']
    elif environment.get('ORANGE_CANCEL_PROTOCOL_TESTS'):command+=['input_cases::cancel_cases','--','--test-threads=1']
    elif environment.get('ORANGE_CLEANUP_PROTOCOL_TESTS'):command+=['input_cases::cleanup_cases','--','--test-threads=1']
    elif environment.get('ORANGE_WORKER_OUTPUT_TESTS'):command+=['input_cases::output_cases','--','--test-threads=1']
    elif environment.get('ORANGE_WORKER_RENEWAL_TESTS'):command+=['input_cases::renewal_cases','--','--test-threads=1']
    if features=="integration-tests" and command[-1]=="--locked":
        from worker_fixture_groups import run_complete
        run_complete(command,ROOT,environment)
    else:
        passed=False
        with subprocess.Popen(command,cwd=ROOT,env=environment,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True) as process:
            for line in process.stdout:
                sys.stdout.write(line);sys.stdout.flush()
                if re.search(r'test result: ok\. [1-9][0-9]* passed; 0 failed;',line):passed=True
            code=process.wait()
        if code:raise SystemExit(code)
        if not passed:raise SystemExit('No actual selected Worker tests passed; refusing an empty-filter success')
    if not environment.get("ORANGE_PERSONAL_ORDER_TEST"):
        subprocess.run(worker_gateway(cargo),cwd=ROOT,env=environment,check=True)
if environment.get("ORANGE_TEST_HISTORICAL_SCHEMA_ONLY"):print("PASS real historical gateway control session across migration from schema "+historical_only)
elif environment.get('ORANGE_BUYER_DISPATCH_TEST'):print('PASS revoked buyer authority, tenant queue isolation and restoration on mTLS')
elif environment.get('ORANGE_MODEL_EXECUTION_LIMIT_TEST'):print('PASS actual model concurrency authority, legacy subjects and migration')
elif environment.get('ORANGE_FAIR_DISPATCH_TEST'):print('PASS real PostgreSQL and mTLS tenant rotation, quota fencing and pre-start retry eligibility')
elif environment.get('ORANGE_INCIDENT_SOURCE_DRILL'):print('PASS actual lost mTLS start reply, retained single grant, no released hold or replay')
elif environment.get('ORANGE_SUBMIT_CRASH_TEST'):print('PASS HTTP submission fault injection, committed reservation replay and durable queue recovery')
elif environment.get('ORANGE_SIX_JOURNEY_TEST'):print('PASS six product journeys on the local CPU marketplace; isolated merchant and enrollment fixtures')
elif environment.get('ORANGE_AUDIO_GRANT_TESTS'):print('PASS bounded ASR input grants, real authenticated range reads and revocation')
elif environment.get('ORANGE_TRANSCRIPTION_OBSERVATION_TESTS'):print('PASS real registered CPU ASR observation on the mTLS gateway; independent review fixture, no Job admission or charge')
elif environment.get('ORANGE_QUEUE_EXPIRY_TESTS'):print('PASS actual PG deadline/queue release and protocol fencing; identity/scheduler/ACK fixtures, no physical cleanup claim')
elif environment.get('ORANGE_WITHDRAW_TESTS'):print('PASS actual HTTP router/PG withdrawal barriers, old-snapshot races, original-requester authority and existing cancellation with separate declared cleanup; identity/quote/cleanup fixtures, no new physical model certification')
elif environment.get('ORANGE_JOB_QUERY_TESTS'):print('PASS actual current-user HTTP router/PostgreSQL metadata isolation and pagination; declared identity/quote fixtures, no network mTLS/model or output-content certification')
elif not environment.get('ORANGE_REAL_WORKER_PROFILE'):print('PASS real mTLS/PostgreSQL control and E08 SQLite/Broker receive/start barriers; explicit CA, profile, OS/device and raw-ACK fixtures, no model engine, physical cleanup or settlement')
