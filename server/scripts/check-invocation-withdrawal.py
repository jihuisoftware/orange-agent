#!/usr/bin/env python3
"""Real original-submission withdrawal: no synthetic Job/refund/cleanup completion."""
import os
import re
from pathlib import Path
import subprocess
ROOT=Path(__file__).resolve().parents[1]
env=os.environ.copy()
env.setdefault("CARGO_TARGET_DIR",str(ROOT/".local/acceptance-targets/invocation-withdrawal"))
env.setdefault("CARGO_INCREMENTAL","0")
env.setdefault("CARGO_PROFILE_DEV_DEBUG","0")
env.setdefault("CARGO_BUILD_JOBS","2")
for flag in ['ORANGE_REAL_WORKER_PROFILE','ORANGE_WEB_COMPUTE_TESTS','ORANGE_WORKER_HOST_TESTS','ORANGE_PRICED_WORKER_TESTS','ORANGE_WORKER_OUTPUT_TESTS','ORANGE_WORKER_RENEWAL_TESTS','ORANGE_CLEANUP_PROTOCOL_TESTS','ORANGE_CLEANUP_REAL_TESTS','ORANGE_CANCEL_PROTOCOL_TESTS','ORANGE_CANCEL_REAL_TESTS','ORANGE_JOB_QUERY_TESTS','ORANGE_WITHDRAW_TESTS','ORANGE_QUEUE_EXPIRY_TESTS']:
    env.pop(flag,None)
env['ORANGE_WITHDRAW_TESTS']='1'
subprocess.run([os.sys.executable,ROOT/'scripts/check-artifact-contract.py'],cwd=ROOT,env=env,check=True)
expected={
    "accepted_job_uses_existing_cancellation_without_inventing_prevention",
    "concurrent_submit_and_withdraw_leave_either_prevented_or_one_cancelled_job",
    "expiry_before_barrier_commit_rolls_back_the_entire_stop",
    "failed_withdrawal_event_rolls_back_barrier_and_does_not_block_original_submission",
    "organization_metadata_membership_cannot_fence_an_unattributed_quote",
    "original_organization_requester_can_stop_after_spend_revocation_but_other_owner_cannot",
    "prevented_submission_is_immutable_and_never_reserves_or_claims_cleanup",
    "running_original_withdrawal_retains_hold_until_separate_cpu_cleanup",
    "submit_snapshot_started_before_waited_barrier_cannot_miss_the_barrier",
    "transient_submit_conflicts_replay_only_confirmed_rollbacks_under_one_key",
    "two_waiting_identical_withdrawals_return_the_same_original_receipt",
    "withdrawal_rechecks_authentication_and_csrf_even_on_original_receipt",
}
with subprocess.Popen([os.sys.executable,ROOT/'scripts/check-worker-session.py'],cwd=ROOT,env=env,
                      stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True) as child:
    for output in child.stdout:
        print(output,end="",flush=True)
        case=re.fullmatch(r"test input_cases::withdrawals::(\w+) \.\.\. ok",output.rstrip())
        if case:expected.discard(case[1])
    if child.wait() or expected:
        raise RuntimeError("Incomplete invocation withdrawal suite; missing cases: "+", ".join(sorted(expected)))
print('PASS immutable pre-admission barrier, current authority, original receipt and serializable races; existing cancellation retains separate resource/financial completion')
