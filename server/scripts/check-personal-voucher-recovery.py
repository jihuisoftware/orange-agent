"""Exercise concurrent claims and rollback in the shipped USD sandbox, never a user DB."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
import hashlib
import http.client
import json
import os
from pathlib import Path
import runpy
import secrets
import subprocess
import threading
from urllib.parse import urlsplit
import uuid

from platform_package_smoke import listening
from verified_platform_archive import unpack_archive
from voucher_fixture import voucher_database

SERVER = Path(__file__).resolve().parents[1]
H = runpy.run_path(str(SERVER / 'scripts/check-personal-pairing.py'))


def require(condition, message):
    if not condition:
        raise ValueError(message)


def sha(path):
    with path.open('rb') as source:
        return hashlib.file_digest(source, 'sha256').hexdigest()


def race(*actions):
    gate = threading.Barrier(len(actions), timeout=15)

    def run(action):
        gate.wait()
        return action()

    with ThreadPoolExecutor(max_workers=len(actions)) as pool:
        return list(pool.map(run, actions))


def new_id():
    return str(uuid.uuid4())


def fixture(sql):
    user, owner, session, pairing = (new_id() for _ in range(4))
    token = f'op1.{pairing}.{secrets.token_hex(32)}'
    sql(f"""
        INSERT INTO owners(owner_id) VALUES ('{owner}');
        INSERT INTO wallets(owner_id) VALUES ('{owner}');
        INSERT INTO users(user_id,issuer,subject,personal_owner_id)
            VALUES ('{user}','local-recovery','{user}','{owner}');
        INSERT INTO user_sessions(token_hash,session_id,user_id,csrf_token,auth_time,idle_expires_at,absolute_expires_at)
            SELECT '{secrets.token_hex(32)}','{session}','{user}','{new_id()}',t,t+800,t+900
            FROM (SELECT floor(extract(epoch FROM clock_timestamp()))::bigint t)x;
        INSERT INTO personal_job_pairings(pairing_id,session_id,user_id,owner_id,verifier,expires_unix,accepted,desktop_scope)
            VALUES ('{pairing}','{session}','{user}','{owner}','{H['digest'](token)}',
                floor(extract(epoch FROM clock_timestamp()))::bigint+180,true,'checkout:test');
        INSERT INTO personal_job_grants(grant_id,session_id,user_id,owner_id,verifier,created_unix,expires_unix,desktop_scope)
            SELECT pairing_id,session_id,user_id,owner_id,verifier,expires_unix-180,expires_unix+400,desktop_scope
            FROM personal_job_pairings WHERE pairing_id='{pairing}';
    """)
    return user, owner, session, token


def redeem(origin, account, card):
    user, owner, _, token = account
    addr = urlsplit(origin)
    require(addr.hostname=='127.0.0.1', 'test must be local')
    client = http.client.HTTPConnection(addr.hostname, addr.port, timeout=10)
    try:
        client.request('POST','/api/v1/automation/test-checkout/redeem',
                       json.dumps(dict(user_id=user,owner_id=owner,code=card['code'])),
                       {'content-type':'application/json','authorization':'Bearer '+token,
                        'x-orange-ledger':'usd-micro-v1'})
        response = client.getresponse()
        body = response.read(4097)
        require(len(body)<=4096 and card['code'].encode() not in body and token.encode() not in body, 'private response')
        require(response.getheader('x-orange-ledger')=='usd-micro-v1','wrong response unit')
        if response.status == 200:
            data = json.loads(body)
            require(data['owner_id']==owner and data['user_id']==user and data['voucher_id']==card['voucher_id']
                    and data['usd_micros']=='10000000','wrong credit')
        else:
            require(all(key.encode() not in body for key in (card['voucher_id'],user,owner)), 'error disclosed ID')
        return response.status
    finally:
        client.close()


def check(api, url, checker):
    identity = SERVER/'.local/identity/user-config.json'
    config = json.loads(identity.read_bytes())
    require(config['issuer']==H['ISSUER'] and config['user_origin']==H['SITE'] and config['environment']=='dev','local identity')
    env = dict(PATH=os.defpath, ORANGE_ENV='development', DATABASE_URL=url,
               ORANGE_USER_CONFIG_FILE=str(identity),ORANGE_USER_BIND='127.0.0.1:0')
    sql = H['database_client'](url)

    def cli(*args, review=False):
        state = dict(env, DATABASE_URL=checker) if review else env
        p = subprocess.run([api,'--usd-sandbox',*args],env=state,capture_output=True,timeout=30)
        if p.returncode:
            require(p.returncode>0 and not p.stdout and b'panic' not in p.stderr,'unexpected process termination')
            return None
        return json.loads(p.stdout)

    require(cli('init')['fee_bps']==500,'expected USD fee')
    first, second = fixture(sql), fixture(sql)
    cards = []
    for sale in ('alpha','beta','gamma'):
        card = cli('issue','purchased','10','stress116')
        require(cli('activate',card['voucher_id'],sale,'590000')['activated'],'activation')
        cards.append(card)
    a,b,c = cards
    with listening(api,env,'User API') as origin:
        results = race(lambda:redeem(origin,first,a), lambda:redeem(origin,second,a))
        require(sorted(results)==[200,422],'two users must not share a credit')
        owner, other = (first,second) if results[0]==200 else (second,first)
        require(redeem(origin,other,b)==200,'second card')
        require(redeem(origin,owner,c)==200,'third card')
    with listening(api,env,'User API') as origin:
        require(redeem(origin,owner,a)==200 and redeem(origin,other,a)==422,'ownership after restart')
        sql(f"UPDATE user_sessions SET revoked=true WHERE session_id='{owner[2]}'")
        require(redeem(origin,owner,a)==401,'revoked redemption retry')
    def balances():
        return sql(f"""SELECT purchased,reserved_purchased FROM wallets
            WHERE owner_id IN ('{owner[1]}','{other[1]}') ORDER BY owner_id='{owner[1]}' DESC""")
    require(balances()=='20000000|0\n10000000|0','initial credit')
    requests = [new_id(),new_id()]
    def hold(sale,key):
        return cli('hold',sale,key,'700')
    results = race(lambda:hold('alpha',requests[0]),lambda:hold('alpha',requests[1]))
    require(sum(r is not None for r in results)==1,'multiple holds')
    key = next(k for k,r in zip(requests,results) if r is not None)
    require(cli('inspect','alpha')['last_request']==key,'wrong request')
    require(hold('beta',key) is None and hold('gamma',key) is None,'cross-sale reuse')
    require(balances()=='13000000|7000000\n10000000|0','wrong hold')
    def finish(sale,key,status='succeeded',ref='channel_1',review=True):
        return cli('finish',sale,key,'700',status,ref,review=review)
    require(finish('alpha',key,review=False) is None,'maker approved own request')
    # Raise on the last INSERT after wallet, purchase lot and journal updates.
    # A sequence survives rollback and proves the fault was actually reached.
    sql("""CREATE SEQUENCE recovery_fault_seq;
        GRANT USAGE ON SEQUENCE recovery_fault_seq TO oa_checker;
        CREATE FUNCTION recovery_fault() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
            PERFORM nextval('recovery_fault_seq');
            RAISE EXCEPTION 'test: receipt storage interrupted';
        END $$;
        CREATE TRIGGER recovery_fault BEFORE INSERT ON personal_voucher_return_receipts
            FOR EACH ROW EXECUTE FUNCTION recovery_fault();""")
    require(finish('alpha',key) is None,'receipt fault not enforced')
    require(sql('SELECT is_called FROM recovery_fault_seq')=='t','fault never reached')
    require(sql('SELECT count(*) FROM ledger_transactions')=='4','journal after rollback')
    require(balances()=='13000000|7000000\n10000000|0','rollback changed wallet')
    snapshot = cli('report','stress116')
    require(snapshot['mismatches']==0 and snapshot['refund_held']=='7000000' and snapshot['refunded']=='0','rollback drift')
    sql('DROP TRIGGER recovery_fault ON personal_voucher_return_receipts;')
    outcomes = race(*(lambda:finish('alpha',key) for _ in range(4)))
    require(all(r and r['state']=='succeeded' for r in outcomes),'duplicate finalization')
    require(finish('alpha',key,'failed') is None,'late contradiction')
    key2 = new_id()
    require(hold('beta',key2)['state']=='held','second hold')
    require(finish('beta',key2) is None,'duplicate channel receipt')
    require(cli('inspect','beta')['outcome']=='held','duplicate receipt changed state')
    require(balances()=='13000000|0\n3000000|7000000','wrong channel recovery')
    require(finish('beta',key2,'failed','channel_2')['state']=='failed','failure restoration')
    key3 = new_id()
    require(hold('gamma',key3)['state']=='held','third hold')
    decisions = race(lambda:finish('gamma',key3,'failed','channel_3'),
                     lambda:finish('gamma',key3,'succeeded','channel_4'))
    require(sum(r is not None for r in decisions)==1,'conflicting decisions both applied')
    status = next(r['state'] for r in decisions if r)
    require(status in ('failed','succeeded') and cli('inspect','gamma')['outcome']==status,'invalid terminal receipt')
    refunded = 7000000 if status=='failed' else 14000000
    require(balances()==f'{20000000-refunded}|0\n10000000|0','unexpected wallet after races')
    report = cli('report','stress116')
    require(report['mismatches']==0 and report['redeemed']==3 and report['channel_cost']=='1770000'
            and int(report['refunded'])==refunded and int(report['available'])==30000000-refunded
            and report['refund_held']==report['job_held']=='0','final reconciliation')
    require(sql('SELECT count(*) FROM ledger_transactions')=='9'
            and sql("""SELECT count(*) FROM personal_voucher_return_receipts
                     JOIN personal_voucher_returns USING(request_id) WHERE maker<>checker""")=='3','duplicate or unreviewed ledger entry')
    for value in [*owner,*other,*[card[k] for card in cards for k in ('code','voucher_id')],'alpha','beta','gamma']:
        require(value not in json.dumps(report),'private value in report')
    return dict(users=2,claimed_once=True,restart_replay=True,revoked_http=401,
                holds_contending=2,holds_accepted=1,reused_request_rejected=True,
                receipt_write_failure_rolled_back=True,repeated_approvals=4,
                late_contradiction_rejected=True,reused_channel_receipt_rejected=True,
                conflicting_finals_accepted=1,independently_reviewed=3,
                ledger_transactions=9,report=report)


def main():
    os.umask(0o077)
    require(__debug__,'assertions required')
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--archive', type=Path, required=True)
    parser.add_argument('--sha256', required=True, help='Trusted SHA-256 of the service archive')
    args = parser.parse_args()
    env = {}
    with unpack_archive(args.archive, args.sha256) as kit, voucher_database('orange_trial_', env) as (_, url):
        api = kit/'bin/orange-user-api'
        result = check(api, url, env['ORANGE_VOUCHER_CHECKER_URL'])
        result['api_sha256'] = sha(api)
    result.update(service_sha256=args.sha256, at=datetime.now(timezone.utc).isoformat(timespec='seconds'),
                  identity='two local fixture sessions', transport='loopback HTTP', source_sha256=sha(Path(__file__)))
    print(json.dumps(result, sort_keys=True))


if __name__ == '__main__':
    main()
