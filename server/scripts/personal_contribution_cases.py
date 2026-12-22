"""Settings API and SQL barrier cases on an owned, temporary development database."""
import concurrent.futures
import json
import uuid


def uid():
    return str(uuid.uuid4())


def clocks(sql):
    def opened(zone, days, start, end, instant):
        return sql(f"SELECT personal_window_open('{zone}',{days},{start},{end},'{instant}'::timestamptz)")=="t"
    # Monday local 22:00 until Tuesday local 02:00 (JST).
    assert not opened("Asia/Tokyo",1,1320,120,"2026-12-14 12:59:59+00")
    assert opened("Asia/Tokyo",1,1320,120,"2026-12-14 13:00:00+00")
    assert opened("Asia/Tokyo",1,1320,120,"2026-12-14 16:59:59+00")
    assert not opened("Asia/Tokyo",1,1320,120,"2026-12-14 17:00:00+00")
    assert not opened("Asia/Tokyo",2,1320,120,"2026-12-14 16:59:59+00")
    assert opened("UTC",64,1380,30,"2026-12-14 00:29:00+00")
    for hour in (5,6):
        assert opened("America/New_York",64,60,120,f"2026-11-01 0{hour}:30:00+00")
    for instant in ("2026-03-08 06:59:59+00","2026-03-08 07:00:00+00"):
        assert not opened("America/New_York",64,120,180,instant)
    assert opened("Asia/Shanghai",127,0,1440,"2026-12-14 15:59:59+00")
    assert not opened("No/Zone",127,0,1440,"2026-12-14 12:00:00+00")
    print("PASS weekly civil time, overnight ownership, exclusive end and DST gap/fold",flush=True)


def offers(sql,node,profile):
    meter=uid().ljust(64,"f").replace("-","a")
    sql(f"""BEGIN;
        INSERT INTO model_legacy_profile_pins(execution_profile_id,model_version_id,model_sha256,execution_profile_digest)
             VALUES('{profile}','{profile}','{'a'*64}','{'f'*64}');
        INSERT INTO reviewed_execution_profiles(execution_profile_id,model_version_id,model_sha256,execution_profile_digest)
             SELECT execution_profile_id,model_version_id,model_sha256,execution_profile_digest
             FROM model_legacy_profile_pins WHERE execution_profile_id='{profile}';
        INSERT INTO trusted_meter_profiles(profile_digest,descriptor) VALUES('{meter}','{{}}');
        INSERT INTO text_prices(price_version,node_id,execution_profile_id,meter_profile_digest,input_price,output_price,output_limit,fee_bps)
             VALUES('{profile}-txt','{node}','{profile}','{meter}',2000,6000,128,2000);
        INSERT INTO transcription_prices(price_version,node_id,execution_profile_id,price_per_minute,fee_bps,review_digest,admission,enabled)
             VALUES('{profile}-asr','{node}','{profile}',101,1000,'{'d'*64}','development_only',true);
        COMMIT;""")


def exercise_settings(ctx, sql, owner, user, key, revoke, old_keys, request, node_state, attempt):
    clocks(sql)
    base="/api/v1/automation/supply"
    node="settings-test"
    node_state(sql,owner,user,node)
    offers(sql,node,"settings-fixture")

    def read():
        code,_,body=request(ctx,"GET",base,key)
        assert code==200
        page=json.loads(body)
        assert page["scope"]=="supply:settings"
        return next(v for v in page["data"] if v["node_id"]==node)

    def put(body,status=200,*,target=node,auth=key,rid=None):
        code,_,raw=request(ctx,"PUT",base+"/"+target+"/settings",dict(auth,**{"Idempotency-Key":rid or uid()}),body)
        assert code==status,(code,status,body["action"])
        return json.loads(raw)

    def rates(modality):
        code,_,raw=request(ctx,"GET",base+"/"+node+"/rates?modality="+modality,key)
        assert code==200
        page=json.loads(raw)
        assert page["user_id"]==user and page["owner_id"]==owner and page["node_version"]=="1"
        offer,=page["data"]
        return offer

    initial=dict(action="window",node_version="1",expected_revision="0",zone="UTC",days=127,start_minute=0,end_minute=1440)
    assert read()["settings"]["local_state"]=="legacy"
    for auth in old_keys:
        put(initial,403,auth=auth)
        assert request(ctx,"GET",base+"/"+node+"/rates?modality=text",auth)[0]==403
        assert all("settings" not in item for item in json.loads(request(ctx,"GET",base,auth)[2])["data"])
    assert request(ctx,"PUT",base+"/"+node,dict(key,**{"Idempotency-Key":uid()}),
                   dict(action="pause",node_version="1",expected_revision="0"))[0]==403
    for target in ("hidden","wrong-environment"):
        put(initial,404,target=target)
        assert request(ctx,"GET",base+"/"+target+"/rates?modality=text",key)[0]==404
    for field,bad in (("days",128),("days",0),("start_minute",-1),("end_minute",0),("zone","No/Zone"),
                      ("expected_revision","00"),("zone","UTC+08"),("unsafe",True)):
        put(dict(initial,**{field:bad}),422)
    put(dict(initial,node_version="2"),409)
    rid=uid()
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        a,b=list(pool.map(lambda _:put(initial,rid=rid),range(2)))
    assert a==b and a["revision"]=="1"
    put(initial,409)
    put(dict(initial,zone="Asia/Tokyo"),409,rid=rid)
    assert read()["ready"] and read()["settings"]["window_open"]

    # Deny a new job after publication, then deny a late first positive ACK
    # on a still-current connection, without turning unknown into a rejection.
    offer=attempt(sql,owner,user).replace("'personal-a'","'settings-test'")
    def denied(statement):
        sql("DO $$ BEGIN "+statement+" RAISE EXCEPTION 'dispatch leaked'; EXCEPTION WHEN SQLSTATE 'OA129' THEN NULL; END $$;")
    closed_day=int(sql("SELECT 1 << ((extract(isodow FROM clock_timestamp() AT TIME ZONE 'UTC')::integer+2)%7)"))
    put(dict(initial,days=closed_day,expected_revision="1"))
    assert not read()["ready"] and not read()["settings"]["window_open"]
    denied(offer)
    put(dict(initial,expected_revision="2"))
    sql(offer)
    put(dict(initial,days=closed_day,expected_revision="3"))
    start="""UPDATE worker_execution_attempts SET state='started',ack_digest='fixture',execution_journal_id='journal',
        broker_grant_id='grant',broker_epoch=1,slot_generation=1,start_budget_ms=12000 WHERE node_id='settings-test';"""
    denied(start)
    put(dict(initial,expected_revision="4",days=0,end_minute=0))
    sql("""INSERT INTO worker_admission(node_id,session_id,connection_epoch,observation)
        SELECT node_id,session_id,connection_epoch,'user_active' FROM worker_sessions WHERE node_id='settings-test'""")
    for state in ("user_active","on_battery","checking","manual_wait","power_unavailable","idle_unavailable","busy"):
        sql(f"UPDATE worker_admission SET observation='{state}',observed_at=clock_timestamp() WHERE node_id='settings-test'")
        assert read()["settings"]["local_state"]==state
        denied(start)
    sql("UPDATE worker_admission SET observation='ready_auto',observed_at=clock_timestamp()-interval '7 seconds' WHERE node_id='settings-test'")
    assert read()["settings"]["local_state"]=="stale"
    denied(start)
    sql("UPDATE worker_admission SET connection_epoch=2,observed_at=clock_timestamp() WHERE node_id='settings-test'")
    denied(start)
    sql("UPDATE worker_execution_attempts SET state='rejected' WHERE node_id='settings-test'")
    assert not read()["ready"]
    assert sql("SELECT count(*) FROM personal_setting_changes WHERE kind='window'")=="5"
    print("PASS scoped settings, idempotent revisions, dispatch and first-ACK window checks, unavailable and stale observations",flush=True)

    item=rates("text")
    assert item["meets"] and item["first_rate"]=="2000" and item["fee_bps"]==2000
    minimum=dict(modality="text",input_per_1000="1600",output_per_1000="4800")
    rate=dict(action="rate",price_version=item["price_version"],profile=item["profile"],
              node_version="1",expected_revision="0",minimum=minimum)
    put(rate,403,auth=old_keys[1])
    put(dict(rate,profile="other"),409)
    for amount in ("01","-1","1.0","9223372036854775808",2):
        put(dict(rate,minimum=dict(minimum,input_per_1000=amount)),422)
    key1=uid()
    assert put(rate,rid=key1)["revision"]=="1"
    assert rates("text")["meets"]
    put(dict(rate,expected_revision="1",minimum=dict(minimum,output_per_1000="4801")))
    assert not rates("text")["meets"]
    assert put(rate,rid=key1)["revision"]=="1" and rates("text")["revision"]=="2"
    assert sql("SELECT provider_rate_allows('settings-test','settings-fixture','text',2000,6000,2000)")=="f"
    audio=rates("transcription")
    put(dict(rate,price_version=audio["price_version"],minimum=dict(modality="transcription",per_minute="91")))
    assert not rates("transcription")["meets"]
    assert sql("SELECT count(*) FROM provider_rate_revisions WHERE node_id='settings-test'")=="3"
    assert request(ctx,"DELETE",revoke,key)[0]==204
    put(rate,401,rid=key1)
    assert request(ctx,"GET",base+"/"+node+"/rates?modality=text",key)[0]==401
    print("PASS net price fee boundaries, exact units, frozen replay, modality isolation and revoke-before-replay",flush=True)
