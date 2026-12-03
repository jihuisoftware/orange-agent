"""Original posting month witnesses for the owned historical job-admission fixture."""
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import os
import time
from urllib.parse import urlencode
from uuid import uuid4
from acceptance_origins import reserve_origins


def original_dates(sql,orders):
    sql("""CREATE TABLE fixture_reservation_dates(invocation_id text PRIMARY KEY,posted_at timestamptz NOT NULL);
        CREATE FUNCTION fixture_set_reservation_date() RETURNS trigger LANGUAGE plpgsql AS $$
        DECLARE t timestamptz;
        BEGIN SELECT d.posted_at INTO t FROM jobs j JOIN fixture_reservation_dates d USING(invocation_id)
              WHERE NEW.business_key='reserve:'||j.job_id AND NEW.owner_id=j.owner_id;
              IF FOUND THEN NEW.created_at=t; END IF; RETURN NEW; END $$;
        CREATE TRIGGER fixture_set_reservation_date BEFORE INSERT ON ledger_transactions
        FOR EACH ROW WHEN (NEW.business_key LIKE 'reserve:%') EXECUTE FUNCTION fixture_set_reservation_date();""")
    for order,stamp in zip(orders,("2024-12-31T23:59:59.999999Z","2025-01-01T00:00:00Z","2024-12-31T20:00:01-04:00"),strict=True):
        inv=order[2]["invocation_id"]
        sql(f"INSERT INTO fixture_reservation_dates VALUES('{inv}','{stamp}')")


class MonthCase:
    def __init__(self,api,request,sql,team,reader,user,member):
        self.api,self.request,self.sql,self.team,self.reader,self.user=api,request,sql,team,reader,user
        self.path="/api/v1/organizations/"+team+"/compute-usage"
        sql(f"INSERT INTO memberships(organization_id,user_id,role) VALUES('{team}','{user}','billing')")
        self.get("?period=2024-12",member,403)
        self.get("",{},401)
        for bad in ("0000-12","2025-13","2025-00","25-1","2025-01-01","2025-01&other=1","2025-01&period=2024-12"):
            self.get("?period="+bad,reader,422)
        self.expect("2024-12",1,0,7,0);self.expect("2025-01",2,0,14,0)
        current=self.get("",reader)["period"]
        assert current==sql("SELECT to_char(statement_timestamp() AT TIME ZONE 'UTC','YYYY-MM')")
        self.expect("2024-11",0,0,0,0)
        outsider=str(uuid4())
        sql(f"INSERT INTO owners(owner_id) VALUES('{outsider}');INSERT INTO organizations(organization_id,name) VALUES('{outsider}','Separate billing scope')")
        code,_,_=request(api,self.path.replace(team,outsider),"GET",reader,None)
        assert code in (403,404)

    def get(self,query,headers,status=200):
        code,meta,raw=self.request(self.api,self.path+query,"GET",headers,None)
        data=json.loads(raw)
        assert code==status and meta["cache-control"]=="no-store",(status,code,data.get("code"))
        return data

    def expect(self,period,pending,closed,held,spent):
        actual=self.get("?"+urlencode(dict(period=period)),self.reader)
        assert actual==dict(organization_id=self.team,period=period,pending_jobs=str(pending),closed_jobs=str(closed),
                            reserved_microcredits=str(held),spent_microcredits=str(spent)),actual

    def incomplete(self):
        tx,missing=str(uuid4()),str(uuid4())
        self.sql(f"""INSERT INTO ledger_transactions(transaction_id,owner_id,business_key,created_at)
                 VALUES('{tx}','{self.team}','reserve:{missing}','2024-10-01T00:00:00Z')""")
        data=self.get("?period=2024-10",self.reader,503)
        assert data["code"]=="MONTHLY_USAGE_INCOMPLETE" and "spent_microcredits" not in data
        self.expect("2024-12",0,1,0,0)
        print(json.dumps(dict(incomplete_period_status=503,unrelated_month_readable=True)),flush=True)

    def browser(self,web,site,tmp,session,*,period_caps=False):
        reserve_origins(43122)
        node=Path.home()/".nvm/versions/node/v22.23.2/bin/node"
        assert subprocess.check_output([node,"--version"],text=True).strip()=="v22.23.2"
        subprocess.run([sys.executable,web/"scripts/local-tls.py"],cwd=web,check=True)
        who=str(uuid4());self.sql(f"""INSERT INTO owners(owner_id) VALUES('{who}');
            INSERT INTO users(user_id,issuer,subject,personal_owner_id) VALUES('{who}','period-fixture','{who}','{who}');
            INSERT INTO memberships(organization_id,user_id,role) VALUES('{self.team}','{who}','billing')""")
        auth=session(who)
        f=dict(api=self.api,origin=auth["Origin"],site=str(site),index=hashlib.sha256((site/"index.html").read_bytes()).hexdigest(),
               team=self.team,cookie=auth["Cookie"],shown=str(tmp/"month-shown"))
        if period_caps:
            operator=str(uuid4());self.sql(f"""INSERT INTO owners(owner_id) VALUES('{operator}');
                INSERT INTO users(user_id,issuer,subject,personal_owner_id) VALUES('{operator}','period-owner-fixture','{operator}','{operator}');
                INSERT INTO memberships(organization_id,user_id,role) VALUES('{self.team}','{operator}','owner')""")
            f.update(owner_cookie=session(operator)["Cookie"],current=self.sql("SELECT to_char(now() AT TIME ZONE 'UTC','YYYY-MM')"))
        log=tmp/"period-browser.log"
        with log.open("w") as stream,subprocess.Popen([node,web/"apps/web/scripts/real-organization-usage-month.mjs"],cwd=web,
                env=dict(os.environ,PATH=str(node.parent)+os.pathsep+os.environ["PATH"]),stdin=subprocess.PIPE,stdout=stream,stderr=subprocess.STDOUT,text=True) as browser:
            try:
                browser.stdin.write(json.dumps(f));browser.stdin.close()
                deadline=time.monotonic()+90
                while not (tmp/"month-shown").exists():
                    if browser.poll() is not None:raise RuntimeError("Monthly browser failed: "+log.read_text()[-1400:])
                    if time.monotonic()>deadline:raise TimeoutError("Waiting for the original two periods")
                    time.sleep(.05)
                self.sql(f"UPDATE memberships SET role='viewer' WHERE user_id='{who}' AND organization_id='{self.team}'")
                if browser.wait(timeout=30):raise RuntimeError("Monthly access retirement failed: "+log.read_text()[-1000:])
            finally:
                if browser.poll() is None:browser.kill();browser.wait()
        lines=log.read_text().splitlines()
        if period_caps:
            policy,=[json.loads(line) for line in lines if line.startswith('{"period_cap_index"')]
            assert policy==dict(period_cap_index=f["index"],owner_saved=2500,billing_view_only=True,original_version="1")
            assert self.sql(f"SELECT limit_amount,revision,consumed FROM organization_compute_period_caps WHERE organization_id='{self.team}' AND period='{f['current']}'")=="2500|1|0"
            print(json.dumps(policy),flush=True)
        fact=json.loads(lines[-1])
        assert fact==dict(monthly_index=f["index"],prior_december=True,next_january=True,withdrawn_hidden=True)
        print(json.dumps(fact),flush=True)
