"""Observe actual committed bucket debits across three live API processes in an isolated database."""
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import time
from uuid import uuid4


def verify_intents(servers,old,sql,call,sessions,create_user):
    team=str(uuid4())
    sql(f"INSERT INTO owners(owner_id) VALUES('{team}'); INSERT INTO organizations(organization_id,name) VALUES('{team}','Rate test')")
    users=[str(uuid4()) for _ in range(8)]
    for user in users:create_user(user,team)

    def request(server,user,owner,key=None,media="application/json"):
        key=key or str(uuid4())
        payload=dict(upload_id=key,size_bytes="2",media_type=media,sha256=hashlib.sha256(b"{}").hexdigest())
        route=f"/api/v1/owners/{owner}/uploads"
        status,meta,body=call(server,"POST",route,{**sessions[user],"Idempotency-Key":key},payload)
        if status==429:
            assert body["code"]=="UPLOAD_INTENT_RATE" and body["retry_class"]=="backoff"
            assert meta["cache-control"]=="no-store" and meta["retry-after"]=="5" and meta["x-orange-error-class"]=="quota"
        elif status==200:
            assert body["upload_id"]==key and body["owner_id"]==owner and body["state"]=="staging"
        return status,body,key

    def committed():
        return sql("""SELECT json_build_array((SELECT count(*) FROM artifacts),(SELECT count(*) FROM artifact_uploads),
               (SELECT coalesce(sum(records),0) FROM artifact_capacity),(SELECT count(*) FROM team_resources),
               (SELECT count(*) FROM outbox),(SELECT count(*) FROM ledger_transactions),(SELECT count(*) FROM jobs))""")

    def arrivals(user,owner):
        return sql(f"SELECT string_agg(intent_arrival_us::text,',' ORDER BY kind) FROM artifact_upload_limits WHERE (kind,subject) IN (('user','{user}'),('owner','{owner}'))")

    def burst(count,burst_limit,spacing,who,scope):
        # The upper bound includes any real refill while the concurrent HTTP calls are running.
        start=time.monotonic()
        def submit(i):
            user=who(i)
            return request(servers[i%2],user,scope(i,user))
        with ThreadPoolExecutor(max_workers=6) as pool:results=list(pool.map(submit,range(count)))
        elapsed=time.monotonic()-start
        ok=sum(r[0]==200 for r in results)
        assert all(r[0] in (200,429) for r in results) and burst_limit<=ok<=burst_limit+int(elapsed/spacing) and ok<count,(ok,count,elapsed)
        return results,ok

    user=users[0]
    personal_scope=lambda i,u:u if i%2 else team
    initial=committed()
    results,personal=burst(39,30,2,lambda i:user,personal_scope)
    assert int(json.loads(committed())[0])-int(json.loads(initial)[0])==personal
    winner=next(i for i,r in enumerate(results) if r[0]==200)
    server,owner=servers[winner%2],personal_scope(winner,user)
    before=committed();debits=arrivals(user,owner)
    code,receipt,_=request(server,user,owner,results[winner][2])
    assert code==200 and receipt==results[winner][1]
    assert request(server,user,owner,results[winner][2],"image/png")[0]==409
    assert committed()==before and arrivals(user,owner)==debits

    # Seed a clock-relative full bucket in the owned database for repeatable denial and recovery.
    # Concurrent spending itself was measured above using freshly created principals and actual requests.
    now="floor(extract(epoch FROM clock_timestamp())*1000000)::bigint"
    sql(f"UPDATE artifact_upload_limits SET intent_arrival_us={now}+60000000 WHERE user_id='{user}'")
    orig,old_debits=committed(),arrivals(user,team)
    refused=request(servers[0],user,team)
    assert refused[0]==429 and request(old,user,team)[0]==503
    assert committed()==orig and arrivals(user,team)==old_debits
    assert request(servers[1],users[1],users[1])[0]==200
    time.sleep(5)
    assert request(servers[0],user,team,refused[2])[0]==200
    assert request(servers[0],user,team,refused[2])[0]==200

    # Fresh organization independent of the first user's history.
    org=str(uuid4());sql(f"INSERT INTO owners(owner_id) VALUES('{org}'); INSERT INTO organizations(organization_id,name) VALUES('{org}','Team rate test')")
    members=users[2:]
    for member in members:
        sql(f"INSERT INTO memberships(organization_id,user_id,role) VALUES('{org}','{member}','member')")
    before=json.loads(committed())
    _,team_total=burst(145,120,.5,lambda i:members[i%len(members)],lambda i,u:org)
    after=json.loads(committed())
    assert [after[i]-before[i] for i in (0,1,2,3)]==[team_total]*4
    assert after[-2:]==before[-2:]
    before=committed();snapshot=arrivals(user,org)
    assert request(servers[1],user,org)[0]==403
    assert committed()==before and arrivals(user,org)==snapshot
    print(json.dumps(dict(intent_user_burst=personal,intent_organization_burst=team_total,source_processes=2,
                          legacy_writer_denied=True,replay_debits=0,retry_same_id=True,denied_effects=0)),flush=True)
