"""Run a deployed legacy key inventory while a separate service issues isolated earnings keys."""
import hashlib
import json
import os
import secrets
import uuid

from owner_route_http_fixture import request
from platform_package_smoke import listening


def verify(sql, dsn, old_api, new_api, migrate, old_role, new_role, config):
    prior=int(sql("SELECT max(version) FROM _sqlx_migrations WHERE success"))
    assert prior in (110,111)
    history=f"SELECT version,encode(checksum,'hex') FROM _sqlx_migrations WHERE version<={prior} ORDER BY version"
    before=sql(history)
    sql(f"""GRANT USAGE ON SCHEMA public TO {old_role},{new_role};
        GRANT CREATE ON SCHEMA public TO {old_role};
        GRANT SELECT,INSERT,UPDATE,DELETE ON ALL TABLES IN SCHEMA public TO {old_role},{new_role};
        GRANT USAGE,SELECT ON ALL SEQUENCES IN SCHEMA public TO {old_role},{new_role};""")
    sid=str(uuid.uuid4());token=secrets.token_hex(32);csrf=secrets.token_hex(32)
    sql(f"""INSERT INTO user_sessions(token_hash,session_id,user_id,csrf_token,auth_time,idle_expires_at,absolute_expires_at)
        SELECT '{hashlib.sha256(token.encode()).hexdigest()}','{sid}','author','{csrf}',t,t+900,t+1200
        FROM (SELECT floor(extract(epoch FROM now()))::bigint t)x;""")
    key=str(uuid.uuid4())
    wallet="oa1."+key+"."+secrets.token_hex(32)
    income="oe1."+key+"."+secrets.token_hex(32)
    hdr={"Cookie":"__Host-orange-user="+token,"Origin":json.loads(config.read_bytes())["user_origin"],
         "X-CSRF-Token":csrf,"Idempotency-Key":key,"Content-Type":"application/json"}
    def api(host,path,status,headers=hdr,body=None):
        code,_,raw=request(host,path,"GET" if body is None else "PUT",headers,body)
        assert code==status,(path,code,status)
        return json.loads(raw) if raw and status!=404 else None
    def registration(bearer,scope,audience):
        return dict(verifier=hashlib.sha256(bearer.encode()).hexdigest(),scope=scope,audience=audience,ttl_seconds=600,label="rolling test")
    base=dict(PATH=os.defpath,ORANGE_ENV="development",ORANGE_USER_CONFIG_FILE=str(config),ORANGE_USER_BIND="127.0.0.1:0",ORANGE_METRICS_BIND="127.0.0.1:0")
    wallet_keys="/api/v1/account/api-keys"
    income_keys="/api/v1/account/earnings-keys"
    income_view="/api/v1/automation/account/earnings"
    ka={"Authorization":"Bearer "+income}
    with listening(old_api,dict(base,DATABASE_URL=dsn(old_role)),"User API") as old:
        original=api(old,wallet_keys+"/"+key,200,body=registration(wallet,"wallet:read","orange-personal-automation-v1"))
        api(old,income_keys,404)
        migrate(new_api)
        current=int(sql("SELECT max(version) FROM _sqlx_migrations WHERE success"))
        assert current==113 and sql(history)==before
        sql(f"GRANT SELECT,INSERT,UPDATE ON public.provider_income_keys TO {new_role}")
        assert sql("SELECT has_table_privilege(session_user,'public.provider_income_keys','UPDATE')",old_role)=="f"
        with listening(new_api,dict(base,DATABASE_URL=dsn(new_role),ORANGE_SERVICE_SCHEMA_MODE="verify"),"User API") as new:
            granted=api(new,income_keys+"/"+key,200,body=registration(income,"earnings:read","orange-provider-income-v1"))
            assert api(old,wallet_keys,200)["data"]==api(new,wallet_keys,200)["data"]==[original]
            assert api(new,income_keys,200)["data"]==[granted]
            assert api(new,income_view,200,ka)["owner_id"]=="buyer"
            api(old,"/api/v1/automation/account/wallet",401,ka)
            api(new,income_view,401,{"Authorization":"Bearer "+wallet})
            # The prior deployment may still own user-state writes; it has no grant on the new key table.
            sql("UPDATE users SET active=false WHERE user_id='author'",old_role)
            sql("UPDATE users SET active=true WHERE user_id='author'",old_role)
            api(new,income_view,401,ka)
            api(old,"/api/v1/automation/account/wallet",401,{"Authorization":"Bearer "+wallet})
            assert sql("SELECT count(*) FROM provider_income_keys WHERE revoked_unix IS NOT NULL")=="1"
    migrate(new_api)
    assert sql(history)==before
    return dict(prior_schema=prior,current_schema=current,legacy_key_inventory_preserved=True,distinct_same_id_keys=True,
                old_login_has_provider_update=False,disable_then_reenable_revoked_both=True,repeat_migration_stable=True)
