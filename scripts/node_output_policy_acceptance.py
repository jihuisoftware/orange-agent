"""Exercises governance against the actual Admin API on the owning script's loopback fixture."""
from concurrent.futures import ThreadPoolExecutor
import json
from urllib.parse import urlencode
from uuid import uuid4


class PolicyCase:
    def __init__(self,api,site,node,sql,principal,grant,request,*,kind="resource",scope_id=None):
        self.api,self.node,self.sql,self.request=api,node,sql,request
        self.scope=dict(environment="dev",kind=kind,scope_id=scope_id or node)
        self.query=urlencode(dict(environment="dev",scope_kind=kind,scope_id=self.scope["scope_id"]))
        self.maker,self.mh=principal();self.checker,self.ch=principal()
        for p,h in [(self.maker,self.mh),(self.checker,self.ch)]:
            grant(p,kind,self.scope["scope_id"])
            h.update({"Origin":site,"Content-Type":"application/json","X-CSRF-Token":sql(f"SELECT csrf_token FROM admin_sessions WHERE principal_id='{p}'")})

    def call(self,method,path,headers,data=None,key=None,etag=None,status=200):
        h=dict(headers)
        if key:h["Idempotency-Key"]=key
        if etag:h["If-Match"]='"'+etag+'"'
        code,meta,raw=self.request(self.api,path,method,h,data);body=json.loads(raw)
        assert meta["cache-control"]=="no-store" and code==status,(method,path,status,code,body.get("code"))
        return body

    def policy(self,h=None):
        value=self.call("GET",f"/admin/v1/nodes/{self.node}/output-policy?"+self.query,h or self.mh)
        assert value["node_id"]==self.node and value["scope"]==self.scope
        return value

    def draft(self,change):
        return dict(action_type="node.output_limit",scope=self.scope,target_version=self.policy()["target_version"],
                    ticket_id="fixture-capacity",reason="Review the scheduled output capacity change",payload=dict(node_id=self.node,change=change))

    def create(self,body,h=None,key=None,status=201):
        return self.call("POST","/admin/v1/actions",h or self.mh,body,key or str(uuid4()),status=status)

    def mutate(self,doc,operation,h,key=None,status=None):
        if status is None:status=202 if operation=="execute" else 200
        body={k:doc[k] for k in ("payload_digest","policy_version")}
        if operation=="approvals":body.update(decision="approve",reason="Reviewed original output writer limit")
        return self.call("POST","/admin/v1/actions/"+doc["action_id"]+"/"+operation,h,body,key or str(uuid4()),doc["version"],status)

    def approve(self,change):
        return self.mutate(self.create(self.draft(change)),"approvals",self.ch)

    def receipt_count(self):
        return int(self.sql(f"SELECT count(*) FROM node_output_policy_changes WHERE node_id='{self.node}'"))

    def pause_during_write(self):
        initial=self.policy()
        self.initial=int(self.sql(f"SELECT revision FROM node_output_policy_versions WHERE node_id='{self.node}'"))
        assert self.initial>=2 and initial["target_version"]==f"output-limit-v{self.initial}-default" and initial["effective_limit"]==2
        body=self.draft(dict(mode="set",limit=0));key=str(uuid4());sql=self.sql
        sql(f"UPDATE admin_sessions SET auth_time=extract(epoch FROM now())::bigint-360 WHERE principal_id='{self.maker}'")
        assert self.create(body,status=403)["code"]=="STEP_UP_REQUIRED"
        sql(f"UPDATE admin_sessions SET auth_time=extract(epoch FROM now())::bigint WHERE principal_id='{self.maker}'")
        self.create(dict(body,payload=dict(node_id=self.node,change=dict(mode="default",limit=0))),status=422)
        self.create(dict(body,payload=dict(node_id=self.node,change=dict(mode="set",limit=1025))),status=422)
        doc=self.create(body,key=key)
        assert doc["state"]=="pending_approval" and doc["approval_policy"]=="maker_checker" and self.create(body,key=key)["action_id"]==doc["action_id"]
        self.mutate(doc,"execute",self.mh,status=409);self.mutate(doc,"approvals",self.mh,status=403)
        assert self.policy()["effective_limit"]==2 and self.receipt_count()==0
        approved=self.mutate(doc,"approvals",self.ch)
        assert approved["state"]=="ready" and self.receipt_count()==0
        execute_key=str(uuid4())
        success=self.mutate(approved,"execute",self.mh,key=execute_key)
        assert success["state"]=="succeeded" and success["business_ref"]==self.node
        assert self.mutate(approved,"execute",self.mh,key=execute_key)==success
        row=sql(f"SELECT old_override IS NULL,new_override,prior_revision,applied_revision,maker_id,checker_id FROM node_output_policy_changes WHERE action_id='{doc['action_id']}'")
        assert row==f"t|0|{self.initial}|{self.initial+1}|{self.maker}|{self.checker}"
        now=self.policy();assert now["effective_limit"]==0 and now["target_version"]==f"output-limit-v{self.initial+1}-0"
        assert sql(f"SELECT count(*) FROM outstanding_artifact_uploads WHERE admission_node='{self.node}'")=="1"
        return doc["action_id"]

    def after_release(self):
        sql=self.sql
        stale=self.approve(dict(mode="set",limit=6))
        for n in (4,0):self.mutate(self.approve(dict(mode="set",limit=n)),"execute",self.mh)
        assert self.policy()["target_version"]==f"output-limit-v{self.initial+3}-0"
        count=self.receipt_count();self.mutate(stale,"execute",self.mh,status=412);assert self.receipt_count()==count
        moved=self.create(self.draft(dict(mode="set",limit=5)))
        sql(f"UPDATE nodes SET region_id='hk' WHERE node_id='{self.node}'; UPDATE nodes SET region_id='jp' WHERE node_id='{self.node}'")
        self.mutate(moved,"approvals",self.ch,status=412)
        revoked=self.approve(dict(mode="set",limit=3))
        sql(f"UPDATE admin_grants SET revoked=true WHERE principal_id='{self.checker}'")
        self.mutate(revoked,"execute",self.mh,status=403)
        sql(f"UPDATE admin_grants SET revoked=false WHERE principal_id='{self.checker}'")
        self.mutate(revoked,"execute",self.mh,status=403);assert self.receipt_count()==count
        pair=[self.approve(dict(mode="set",limit=n)) for n in (3,5)]
        def execute(doc):
            path="/admin/v1/actions/"+doc["action_id"]+"/execute"
            body={k:doc[k] for k in ("policy_version","payload_digest")}
            return self.request(self.api,path,"POST",{**self.mh,"Idempotency-Key":str(uuid4()),"If-Match":'"'+doc["version"]+'"'},body)[0]
        with ThreadPoolExecutor(max_workers=2) as workers:assert sorted(workers.map(execute,pair))==[202,412]
        assert self.receipt_count()==count+1
        original=self.mutate(self.approve(dict(mode="default")),"execute",self.mh)
        assert original["state"]=="succeeded" and self.policy()["effective_limit"]==2 and self.policy()["limit_override"] is None
        self.create(self.draft(dict(mode="default")),status=409)
        assert self.receipt_count()==5
        assert sql("SELECT count(*) FROM admin_node_commands")=="0"
        assert sql(f"SELECT count(*) FROM admin_audit e JOIN node_output_policy_changes c ON e.entity_id=c.action_id AND e.principal_id=c.maker_id WHERE c.node_id='{self.node}' AND e.event_type='action.execute'")=="5"

