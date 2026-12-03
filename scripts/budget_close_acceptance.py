"""Own the closure fixture across an actual stop/restart of both current User API processes."""
import json
import hashlib
import os
from pathlib import Path
import subprocess
import sys
from acceptance_origins import reserve_origins
import time
from concurrent.futures import ThreadPoolExecutor
from uuid import uuid4

def uid():return str(uuid4())

class BudgetCloseCase:
    def __init__(self,sql,request,session,roots,order,actors):
        self.sql,self.request,self.order=sql,request,order
        self.manager,self.reviewer,self.billing=actors
        self.member,self.org,self.root=uid(),uid(),uid()
        self.personal=uid()
        d,o,r=self.member,self.org,self.root
        sql(f"""INSERT INTO owners(owner_id) VALUES('{d}'),('{o}');
            INSERT INTO wallets(owner_id,gift) VALUES('{d}',10000),('{o}',10000);
            INSERT INTO users(user_id,issuer,subject,personal_owner_id) VALUES('{d}','budget-close-test','{d}','{d}');
            INSERT INTO organizations(organization_id,name) VALUES('{o}','Closing budget fixture');
            INSERT INTO memberships(organization_id,user_id,role) VALUES('{o}','{self.manager}','owner'),('{o}','{self.reviewer}','admin'),
                ('{o}','{self.billing}','billing'),('{o}','{d}','member');
            INSERT INTO budget_roots(root_budget_id,owner_id,scope_id,limit_amount) VALUES('{r}','{o}','{r}',10000),('{self.personal}','{d}','{self.personal}',500);
            INSERT INTO budget_user_grants(root_budget_id,user_id,can_submit) VALUES('{r}','{d}',true),('{r}','{self.manager}',true);""")
        roots[o]=r;roots[d]=self.personal
        self.auth={u:session(u) for u in (*actors,d)}
        self.path=f"/api/v1/owners/{o}/budgets/{r}/closure"
        self.key=uid()
        self.reason={"reason":"cancelled"}

    def http(self,api,method,path,h,data=None,status=200):
        code,meta,raw=self.request(api,path,method,h,data)
        doc=json.loads(raw)
        assert code==status and meta["cache-control"]=="no-store",(method,path,status,code,doc.get("code"))
        return doc

    def post(self,api,actor,key,data=None,status=200,path=None):
        return self.http(api,"POST",path or self.path,{**self.auth[actor],"Idempotency-Key":key},self.reason if data is None else data,status)

    def status(self,api):
        return self.http(api,"GET",self.path,self.auth[self.billing])

    def job(self,api,order,status=200):
        owner,key,body=order
        return self.http(api,"POST",f"/api/v1/owners/{owner}/jobs",{**self.auth[self.member],"Idempotency-Key":key},body,status)

    def until(self,api,wanted):
        deadline=time.monotonic()+30
        while time.monotonic()<deadline:
            doc=self.status(api)
            if all(doc[k]==v for k,v in wanted.items()):return doc
            time.sleep(.1)
        raise AssertionError(("unreconciled root",self.status(api),wanted))

    def seed_legacy(self,legacy):
        self.paid_order=self.order(self.org,7)
        self.paid=self.job(legacy,self.paid_order)
        self.zero=self.job(legacy,self.order(self.org,0))

    def start(self,first,second,legacy):
        p=f"/api/v1/owners/{self.member}/budgets/{self.personal}/closure"
        self.http(first,"GET",p,self.auth[self.manager],status=403)
        self.post(first,self.member,uid(),path=p)
        assert self.http(first,"GET",p,self.auth[self.member])["state"]=="closed"
        self.http(first,"GET",self.path,{},status=401)
        self.http(first,"GET",self.path,self.auth[self.member],status=403)
        for who in (self.billing,self.member):self.post(first,who,uid(),status=403)
        self.http(first,"POST",self.path,{"Cookie":self.auth[self.manager]["Cookie"],"Idempotency-Key":uid()},self.reason,status=403)
        self.post(first,self.manager,uid(),dict(reason="cancelled",force=True),422)
        self.post(first,self.manager,uid(),dict(reason="complete"),422)
        self.sql(f"""CREATE TABLE fixture_deferred_budget_stop(job_id text PRIMARY KEY);
            INSERT INTO fixture_deferred_budget_stop VALUES('{self.zero['job_id']}');
            CREATE FUNCTION fixture_refuse_stop() RETURNS trigger LANGUAGE plpgsql AS $$
            BEGIN IF EXISTS(SELECT 1 FROM fixture_deferred_budget_stop WHERE job_id=NEW.job_id)
              THEN RAISE EXCEPTION 'isolated budget stop storage fault'; END IF; RETURN NEW; END $$;
            CREATE TRIGGER fixture_refuse_stop BEFORE UPDATE OF execution_state ON jobs
            FOR EACH ROW WHEN(NEW.execution_state='cancelled') EXECUTE FUNCTION fixture_refuse_stop();""")
        before=self.status(first)
        assert before==dict(owner_id=self.org,root_budget_id=self.root,state="active",spent="0",reserved="7",open_jobs="2",closure_id=None,reason=None)
        with ThreadPoolExecutor(max_workers=2) as workers:
            receipts=list(workers.map(lambda api:self.post(api,self.manager,self.key),[first,second]))
        self.receipt=receipts[0];assert self.receipt==receipts[1] and self.receipt["root_budget_id"]==self.root
        assert set(self.receipt)=={"owner_id","root_budget_id","closure_id","reason"} and self.receipt["reason"]=="cancelled"
        self.post(first,self.reviewer,self.key,status=409);self.post(first,self.manager,uid(),status=409)
        late=self.order(self.org,0)
        assert self.job(second,late,409)["code"]=="BUDGET_CLOSING"
        assert self.job(legacy,late,409)["code"]=="JOB_SUBMISSION_REJECTED"
        held=self.until(first,dict(state="closing",reserved="0",open_jobs="1"))
        assert held["closure_id"]==self.receipt["closure_id"] and self.job(second,self.paid_order)["job_id"]==self.paid["job_id"]
        assert self.sql(f"SELECT count(*) FROM budget_closure_job_stops WHERE root_budget_id='{self.root}'")=="1"
        assert self.sql(f"SELECT count(*) FROM jobs WHERE root_budget_id='{self.root}'")=="2"
        assert self.sql(f"SELECT gift,reserved_gift FROM wallets WHERE owner_id='{self.org}'")=="10000|0"

    def restarted(self,api):
        assert self.status(api)["state"]=="closing"
        self.sql("DELETE FROM fixture_deferred_budget_stop")
        closed=self.until(api,dict(state="closed",spent="0",reserved="0",open_jobs="0"))
        assert closed["closure_id"]==self.receipt["closure_id"] and self.post(api,self.manager,self.key)==self.receipt
        assert self.sql(f"SELECT count(*) FROM budget_closure_job_stops WHERE root_budget_id='{self.root}'")=="0"
        assert self.sql(f"SELECT count(*) FROM ledger_transactions WHERE owner_id='{self.org}' AND business_key LIKE 'release:%'")=="2"
        assert self.sql(f"SELECT count(*) FROM outbox WHERE owner_id='{self.org}' AND entity_id='{self.root}' AND event_type='budget.closure_requested'")=="1"
        print(json.dumps(dict(closure_requests=1,imported_queued_jobs=2,queued_released=7,pending_free_job_preserved=True,original_reply_recovered=True,
                              restarted_service=True,released_once_per_job=True,old_writer_denied=True,new_jobs_after_closure=0)),flush=True)

    def browser(self,web,site,api,session):
        reserve_origins(43122)
        node=Path.home()/".nvm/versions/node/v22.23.2/bin/node"
        assert subprocess.check_output([node,"--version"],text=True).strip()=="v22.23.2"
        subprocess.run([sys.executable,web/"scripts/local-tls.py"],cwd=web,check=True)
        user,root,orgroot=uid(),uid(),uid()
        self.sql(f"""INSERT INTO owners(owner_id) VALUES('{user}');INSERT INTO wallets(owner_id,gift) VALUES('{user}',25);
                   INSERT INTO users(user_id,issuer,subject,personal_owner_id) VALUES('{user}','close-browser-fixture','{user}','{user}');
                   INSERT INTO budget_roots(root_budget_id,owner_id,scope_id,limit_amount) VALUES('{root}','{user}','{root}',25),('{orgroot}','{self.org}','{orgroot}',25);""")
        owner=session(user);f=dict(api=api,origin=owner["Origin"],site=str(site),index=hashlib.sha256((site/"index.html").read_bytes()).hexdigest(),
                   owner=user,root=root,cookie=owner["Cookie"],team=self.org,team_root=orgroot,billing_cookie=self.auth[self.billing]["Cookie"])
        run=subprocess.run([node,web/"apps/web/scripts/real-budget-closure.mjs"],cwd=web,env=dict(os.environ,PATH=str(node.parent)+os.pathsep+os.environ["PATH"]),
                text=True,input=json.dumps(f),stdout=subprocess.PIPE,stderr=subprocess.STDOUT,timeout=120)
        print(run.stdout,flush=True);run.check_returncode()
        result=json.loads(run.stdout.splitlines()[-1])
        assert result==dict(closure_index=f["index"],cancelled_confirmation=True,lost_reply_recovered=True,same_key=True,billing_read_only=True)
        assert self.sql(f"SELECT count(*) FROM budget_root_closures WHERE root_budget_id='{root}'")=="1"
        assert self.sql(f"SELECT count(*) FROM budget_root_closures WHERE root_budget_id='{orgroot}'")=="0"
