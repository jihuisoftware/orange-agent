#!/usr/bin/env python3.12
"""Run the operator CLI on source or an unpacked release and test independent capacity/cost boundaries."""
import argparse
import copy
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT=Path(__file__).resolve().parents[1]


def check(package):
    plan=json.loads((package/"config/regional-capacity.example.json").read_bytes())
    tool=package/"scripts/estimate-region-capacity.py"
    with tempfile.TemporaryDirectory() as tmp:
        file=Path(tmp)/"scenario.json"
        def query(value, success=True):
            file.write_text(value if isinstance(value,str) else json.dumps(value))
            run=subprocess.run([sys.executable,"-B",tool,file],cwd=tmp,env={"PATH":os.defpath},capture_output=True,timeout=10)
            if success:
                assert run.returncode==0,run.stderr
                return json.loads(run.stdout)
            assert run.returncode==2 and not run.stdout,run.stdout
        start=query(plan)
        assert set(start["regions"])=={"us","jp","cn","hk"} and start["total_micros"] is None
        for name,row in start["regions"].items():
            capacity=row["capacity"]
            assert row["database"]=="orange_staging_"+name and row["object_prefix"]=="staging/"+name+"/"
            assert row["total_micros"] is None and row["budget_status"]=="unknown" and row["known_subtotal_micros"]=="0"
            assert (capacity["required_pg_connections"],capacity["pg_connection_headroom"])==(75,25)
            assert (capacity["vcpu"],capacity["ram_gib"],capacity["model_egress_bytes"])==(20,48,8906801773)
            assert capacity["log_ingested_bytes"]==4026531840 and capacity["log_retained_bytes"]==1879048192
            assert capacity["backup_bytes"]==69453479936
        test=copy.deepcopy(plan)
        test["regions"]={"us":test["regions"]["us"],"jp":test["regions"]["jp"]}
        test["environment"]="production"
        test["period_days"]=15
        us=test["regions"]["us"]
        jp=test["regions"]["jp"]
        for region in (us,jp):
            region["rates_micros"]={k:0 for k in start["regions"]["us"]["cost_micros"]}
        us["rates_micros"].update(model_egress=17,log_ingest=8,log_storage=16)
        us["rates_micros"]["host_hour.control"]=5
        us["budget_micros"]=3771
        jp["rates_micros"]["log_ingest"]=2**53+1
        test["profiles"]["example"]["database"]["max_connections"]=60
        cost=query(test)
        row=cost["regions"]["us"]
        assert row["database"]=="orange_prod_us" and row["capacity"]["pg_connection_headroom"]==-15
        # Two control hosts * 360 h * 5. Egress rounds up to 142, logs to 15 and 14.
        assert [row["cost_micros"][k] for k in ("host_hour.control","model_egress","log_ingest","log_storage")]==["3600","142","15","14"]
        assert row["total_micros"]=="3771" and row["budget_status"]=="within_budget"
        exact=(15*(2**53+1)+7)//8
        assert cost["regions"]["jp"]["total_micros"]==str(exact) and cost["total_micros"]==str(exact+3771)
        us["budget_micros"]-=1
        us["rates_micros"]["database_storage"]=None
        row=query(test)["regions"]["us"]
        assert row["total_micros"] is None and row["budget_status"]=="over_budget" and row["missing_rates"]==["database_storage"]
        test["profiles"]["example"]["database"]["data_gib"]=0
        assert query(test)["regions"]["us"]["total_micros"]=="3771"
        for path,value in [
                (("regions","xx"),{}),(("environment",),"development"),(("period_days",),False),
                (("regions","us","rates_micros","typo"),9),(("profiles","example","models","unknown"),{}),
                (("profiles","example","database","data_gib"),-1),(("profiles","example","roles","orange-worker"),"1"),
                (("profiles","example","hosts","control","vcpu_per_host"),0)]:
            bad=copy.deepcopy(test);target=bad
            for key in path[:-1]:target=target[key]
            target[path[-1]]=value
            query(bad,False)
        query('{"version":1,"version":1}',False)
    print(json.dumps({"regions":4,"unknown_supplier_cost":True,"checked_model_egress_bytes":8906801773,
                      "exact_synthetic_region_total_micros":"3771","database_overcommit_detected":True,"external_provisioning":False}))


if __name__=="__main__":
    cli=argparse.ArgumentParser()
    cli.add_argument("--package-root",type=Path,default=ROOT)
    if not __debug__:raise SystemExit("Active assertions required")
    check(cli.parse_args().package_root.resolve(strict=True))
