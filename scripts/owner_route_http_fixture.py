"""Read-only owner discovery through a real User API, using fixture user sessions."""
import hashlib
import json
import os
from pathlib import Path
import runpy
import secrets
import uuid

from platform_package_smoke import listening

ROOT=Path(__file__).resolve().parents[1]
request=runpy.run_path(str(ROOT/"scripts/check-api-readiness.py"))["request"]


def qualify(sql, api, dsn, writer, successor, config):
    origin=json.loads(config.read_bytes())["user_origin"]
    person, stranger, organization=[str(uuid.uuid4()) for _ in range(3)]
    def session(user):
        token,csrf=secrets.token_hex(32),secrets.token_hex(32)
        sid=str(uuid.uuid4())
        sql(f"""INSERT INTO user_sessions(token_hash,session_id,user_id,csrf_token,auth_time,idle_expires_at,absolute_expires_at)
            SELECT '{hashlib.sha256(token.encode()).hexdigest()}','{sid}','{user}','{csrf}',t,t+900,t+1800
            FROM (SELECT floor(extract(epoch FROM now()))::bigint t) c""")
        return {"Cookie":"__Host-orange-user="+token},sid
    sql(f"""INSERT INTO owners(owner_id) VALUES('{person}'),('{stranger}'),('{organization}');
        INSERT INTO users(user_id,issuer,subject,personal_owner_id) VALUES('{person}','routes','one','{person}'),('{stranger}','routes','two','{stranger}');
        INSERT INTO organizations(organization_id,name) VALUES('{organization}','Route fixture');
        INSERT INTO memberships(organization_id,user_id,role) VALUES('{organization}','{person}','viewer');""")
    assert sql("SELECT pg_relation_is_updatable('public.owner_route_bindings'::regclass,false)")=="0"
    sql("UPDATE public.owner_route_bindings SET authority_epoch=99 WHERE false",writer,refuse="55000")
    headers,sid=session(person);foreign,_=session(stranger)
    env=dict(PATH=os.defpath,ORANGE_USER_CONFIG_FILE=str(config),ORANGE_ENV="development",DATABASE_URL=dsn(writer),
             ORANGE_USER_BIND="127.0.0.1:0",ORANGE_METRICS_BIND="127.0.0.1:0")
    def activate(owner,epoch,role,domain,policy):
        sql(f"SELECT orange_authority.activate('{owner}',{epoch},repeat('a',64),'{domain}',{policy},'{role}',repeat('b',64))")
    def hold(owner,epoch):
        sql(f"SELECT orange_authority.hold('{owner}',{epoch},repeat('a',64))")
    with listening(api,env,"User API") as service:
        def get(owner,auth,status,query=""):
            code,meta,payload=request(service,f"/api/v1/owners/{owner}/write-authority"+query,headers=auth)
            body=json.loads(payload)
            assert code==status and meta["cache-control"]=="no-store",(code,status,body.get("code"))
            if code==200:
                assert set(body)=={"owner_id","state","home_domain","authority_epoch","policy_version"} and body["owner_id"]==owner
            return body
        assert get(person,{},401)["code"]=="UNAUTHENTICATED"
        assert get(person,foreign,404)["code"]==get(str(uuid.uuid4()),foreign,404)["code"]=="OWNER_NOT_FOUND"
        assert get(person,headers,422,"?role=owner")["code"]=="VALIDATION_ERROR"
        def check(state,epoch,home,policy):
            assert get(person,headers,200)==dict(owner_id=person,state=state,authority_epoch=str(epoch),home_domain=home,policy_version=policy)
        check("legacy",0,None,None)
        hold(person,0);check("fenced",0,None,None)
        activate(person,0,writer,"jp",9007199254740993);check("active",1,"jp","9007199254740993")
        hold(person,1);check("fenced",1,"jp","9007199254740993")
        activate(person,1,successor,"jp",9007199254740994);check("active",2,"jp","9007199254740994")
        hold(organization,0);activate(organization,0,successor,"hk",1)
        assert get(organization,headers,200)["home_domain"]=="hk"
        assert get(organization,foreign,404)["code"]=="OWNER_NOT_FOUND"
        sql(f"UPDATE memberships SET active=false WHERE organization_id='{organization}' AND user_id='{person}'")
        assert get(organization,headers,404)["code"]=="OWNER_NOT_FOUND"
        sql(f"UPDATE user_sessions SET revoked=true WHERE session_id='{sid}'")
        assert get(person,headers,401)["code"]=="UNAUTHENTICATED"
    return dict(legacy=True,unassigned_fence=True,current_epoch="2",policy_version="9007199254740994",
                stale_connection_only_observes=True,team_viewer_can_read=True,withdrawn_membership=404,
                withdrawn_session=401,unknown_and_foreign_same_response=True,non_updatable_projection=True)
