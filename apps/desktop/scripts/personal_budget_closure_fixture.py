"""Owned account fixture for native read-only status after browser-authorized budget retirement."""
import json
from uuid import uuid4

def setup(api_request,origin,user,session,site,csrf,budget_key,wallet_key,sql):
    route="/api/v1/owners/"+user+"/budgets/"
    def close(root):
        code,_,raw=api_request(origin,route+root+"/closure","POST",{"Cookie":"__Host-orange-user="+session,"Origin":site,
             "X-CSRF-Token":csrf,"Idempotency-Key":str(uuid4()),"Content-Type":"application/json"},json.dumps({"reason":"cancelled"}))
        row=json.loads(raw);assert code==200 and row["root_budget_id"]==root and row["owner_id"]==user
        return row["closure_id"]
    # This zero-price terminal Job awaits its original settlement. No device or model is simulated here.
    quote,inv,job,foreign,org=[str(uuid4()) for _ in range(5)]
    sql(f"""BEGIN;
        INSERT INTO quotes(quote_id,owner_id,root_budget_id,invocation_id,projection_digest,price_version,max_amount,expires_at)
        VALUES('{quote}','{user}','b','{inv}','{'a'*64}','desktop-closure-fixture',0,now()+interval '1 hour');
        INSERT INTO jobs(job_id,owner_id,root_budget_id,invocation_id,purpose,quote_id,request_digest,execution_state,reserved,held_gift,held_earned,held_purchased)
        VALUES('{job}','{user}','b','{inv}','primary','{quote}','{'b'*64}','failed',0,0,0,0);
        INSERT INTO ledger_transactions(transaction_id,business_key,owner_id) VALUES('{uuid4()}','reserve:{job}','{user}');
        INSERT INTO owners(owner_id) VALUES('{foreign}'),('{org}');INSERT INTO organizations(organization_id,name) VALUES('{org}','Desktop scope fixture');
        INSERT INTO memberships(organization_id,user_id,role) VALUES('{org}','{user}','owner');
        INSERT INTO budget_roots(root_budget_id,owner_id,scope_id,limit_amount) VALUES('outside-personal','{foreign}','other',10),('team-only','{org}','team',10);
        COMMIT;""")
    a,b=close("a"),close("b")
    headers={"Authorization":"Bearer "+budget_key};prefix="/api/v1/automation/account/budgets/"
    for root,state,count,original in [("a","closed","0",a),("b","closing","1",b)]:
        status,_,raw=api_request(origin,prefix+root+"/closure","GET",headers)
        assert status==200 and json.loads(raw)==dict(user_id=user,budget=dict(owner_id=user,root_budget_id=root,state=state,
            spent="0",reserved="0",open_jobs=count,closure_id=original,reason="cancelled"))
    for path,h,expected in [(prefix+"a/closure",{"Authorization":"Bearer "+wallet_key},403),(prefix+"a/closure",{"Cookie":"__Host-orange-user="+session},401),
                            (prefix+"a/closure",{**headers,"Cookie":"__Host-orange-user="+session},401),(prefix+"a/closure?owner="+org,headers,422),
                            (prefix+"outside-personal/closure",headers,404),(prefix+"team-only/closure",headers,404)]:
        code,_,raw=api_request(origin,path,"GET",h);assert code==expected and "budget" not in json.loads(raw),(expected,code)
    code,_,_=api_request(origin,prefix+"a/closure","POST",headers,b"{}")
    assert code==405
    return {"closed_id":a,"pending_id":b}
