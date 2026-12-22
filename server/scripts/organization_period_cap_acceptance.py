"""Exercise monthly caps across real local HTTP writers, the original reservation ledger and normal cancellation."""
from concurrent.futures import ThreadPoolExecutor
import json
from uuid import uuid4

def verify_caps(sql,request,older,api1,api2,roots,session,order,cancel,facts,actors):
    owner,member,admin=actors
    uid=lambda:str(uuid4())
    org,root=uid(),uid();roots[org]=root
    sql(f"""INSERT INTO owners(owner_id) VALUES('{org}'); INSERT INTO wallets(owner_id,gift) VALUES('{org}',10000);
        INSERT INTO organizations(organization_id,name) VALUES('{org}','Month cap fixture');
        INSERT INTO memberships(organization_id,user_id,role) VALUES('{org}','{owner}','owner'),('{org}','{member}','member'),('{org}','{admin}','admin');
        INSERT INTO budget_roots(root_budget_id,owner_id,scope_id,limit_amount) VALUES('{root}','{org}','monthly-test',10000);
        INSERT INTO budget_user_grants(root_budget_id,user_id,can_submit) VALUES('{root}','{owner}',true),('{root}','{member}',true);""")
    people={k:session(k) for k in actors}
    period,future=sql("SELECT to_char(now() AT TIME ZONE 'UTC','YYYY-MM'),to_char(date_trunc('month',now() AT TIME ZONE 'UTC')+interval '1 month','YYYY-MM')").split('|')
    prefix=f"/api/v1/organizations/{org}"
    def cap(actor,month,limit=None,version=None,status=200,key=None):
        method="GET" if limit is None else "POST"
        path=prefix+"/compute-periods/"+month+"/cap"
        body=None if limit is None else dict(limit_microcredits=str(limit),expected_version=str(version))
        code,h,raw=request(api1,path,method,{**people[actor],"Idempotency-Key":key or uid()},body)
        view=json.loads(raw)
        assert code==status and h["cache-control"]=="no-store",(method,path,status,code,view.get("code"))
        if status==200:assert view["organization_id"]==org and view["period"]==month
        return view
    def send(service,actor,intent):
        _,key,body=intent
        code,h,raw=request(service,f"/api/v1/owners/{org}/jobs","POST",{**people[actor],"Idempotency-Key":key},body)
        doc=json.loads(raw)
        if code==409:assert doc["code"]=="PERIOD_BUDGET_EXCEEDED" and doc["retry_class"]=="never"
        return code,doc
    def funds(month):
        data=cap(owner,month)
        return data["version"],data["limit_microcredits"],data["consumed_microcredits"]

    assert funds(period)==("0",None,None)
    cap(member,period,status=403);cap(member,period,20,0,403);cap(admin,period,20,0,403)
    assert cap(owner,"2024-12",12,0,409)["code"]=="PERIOD_CLOSED"
    initial=order(org,4);status,first=send(api1,owner,initial);assert status==200
    initial_facts=facts(org)
    assert cap(owner,period,3,0,409)["code"]=="PERIOD_LIMIT_BELOW_USAGE" and funds(period)==("0",None,None)
    original=uid();before=cap(owner,period,11,0,key=original)
    assert funds(period)==("1","11","4") and initial_facts==facts(org)
    left,right=order(org,7),order(org,7);attempts=[(api1,owner,left),(api2,member,right)]
    with ThreadPoolExecutor(max_workers=2) as pool:responses=list(pool.map(lambda args:send(*args),attempts))
    assert sorted(r[0] for r in responses)==[200,409],responses
    winner=next(i for i,r in enumerate(responses) if r[0]==200);loser=1-winner
    assert funds(period)==("1","11","11")
    receipt=responses[winner][1];stable=facts(org)
    assert send(*attempts[winner])==responses[winner] and cap(owner,period,11,0,key=original)==before
    assert send(older,attempts[loser][1],attempts[loser][2])[0]==503 and facts(org)==stable
    cap(owner,period,12,0,409);cap(owner,period,10,1,409)
    cancel(api2,people[owner],org,first["job_id"])
    assert funds(period)==("1","11","7")
    cancel(api1,people[attempts[winner][1]],org,receipt["job_id"]);assert funds(period)==("1","11","0")
    status,retry=send(*attempts[loser]);assert status==200 and funds(period)==("1","11","7")
    # An already approved owner ceiling allows an administrator to adjust only within that bound.
    code,_,_=request(api1,prefix+"/budget-policy","POST",{**people[owner],"Idempotency-Key":uid()},
                     dict(expected_version="0",owner_ceiling="12000",hard_limit="10000"))
    assert code==200
    cap(admin,period,12001,1,403);cap(admin,period,8,1);assert funds(period)==("2","8","7")
    next_policy=cap(owner,future,5,0);assert next_policy["consumed_microcredits"]=="0"
    following=order(org,5)
    sql(f"INSERT INTO fixture_reservation_dates VALUES('{following[2]['invocation_id']}','{future}-01T00:00:00Z')")
    status,next_job=send(api2,member,following);assert status==200
    assert funds(future)==("1","5","5") and funds(period)==("2","8","7")
    cancel(api2,people[member],org,next_job["job_id"])
    assert funds(future)==("1","5","0") and funds(period)==("2","8","7")
    cancel(api1,people[attempts[loser][1]],org,retry["job_id"]);assert funds(period)==("2","8","0")
    sql(f"UPDATE memberships SET role='billing' WHERE organization_id='{org}' AND user_id='{admin}'")
    assert cap(admin,period)["consumed_microcredits"]=="0"
    cap(admin,period,8,2,403)
    assert sql(f"SELECT count(*) FROM team_audit WHERE organization_id='{org}' AND kind='budget.period_limit_changed'")=="3"
    assert facts(org)[:3]==[10000,0,0]
    print(json.dumps(dict(original_hold_imported=4,concurrent_budget_winners=1,older_overflow_denied=True,original_receipt_retained=True,
                          configured_months=2,returned_to_original_month=True,changed_policy_audits=3,final_wallet_hold=0)),flush=True)
