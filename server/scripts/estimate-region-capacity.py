#!/usr/bin/env python3.12
"""Estimate steady-state deployment resources and costs from local manifests and explicit operator assumptions."""
import argparse
import json
from pathlib import Path

from environment_topology import topology

ROOT = Path(__file__).resolve().parents[1]
GIB = 1024**3
DB_ROLES = {"orange-user-api", "orange-admin-api", "orange-worker-gateway", "orange-cloud-host-gateway"}
ROLES = DB_ROLES | {"orange-cloud-host-node", "orange-worker"}


def unique(pairs):
    obj = {}
    for key,value in pairs:
        if key in obj:
            raise ValueError("Duplicate input field: "+key)
        obj[key] = value
    return obj


def read(path):
    with path.open("rb") as stream:
        data = stream.read(1024**2+1)
    if len(data) > 1024**2:
        raise ValueError("Sizing input exceeds one MiB")
    return json.loads(data,object_pairs_hook=unique)


def fields(value, expected):
    if not isinstance(value,dict) or set(value) != set(expected):
        raise ValueError("Expected exactly the following fields: "+", ".join(sorted(expected)))


def count(value):
    if type(value) is not int or not 0 <= value <= 2**63-1:
        raise ValueError("Expected an unsigned integer within signed 64-bit range")
    return value


def catalogue():
    inputs = sorted((ROOT.parent/"core/model-runtime/model-manifests").glob("*.json"))
    inputs.append(ROOT/"distribution/sdxl-linux/model-version.json")
    sizes = {}
    for path in inputs:
        model = read(path)
        size = sum(count(f["bytes"]) for f in model["artifacts"])
        version = model["model_version"]
        if not size or size != model["resources"]["artifact_bytes"] or version in sizes:
            raise ValueError("Invalid model byte inventory: "+version)
        sizes[version] = size
    return sizes


def resources(profile, sizes, days):
    fields(profile, {"roles","hosts","database","storage","logs","models"})
    roles = profile["roles"]
    fields(roles, ROLES)
    replicas = {role:count(value) for role,value in roles.items()}
    db = profile["database"]
    fields(db, {"max_connections","other_connections","reserved_connections","data_gib","full_backup_copies","wal_bytes_per_day","wal_retention_days"})
    db = {k:count(v) for k,v in db.items()}
    db_needed = sum(replicas[r] for r in DB_ROLES)*10 + db["other_connections"] + db["reserved_connections"]
    storage, logs = profile["storage"], profile["logs"]
    fields(storage, {"artifact_bytes_per_day","retention_days"})
    fields(logs, {"bytes_per_day","retention_days"})
    retained_artifacts = count(storage["artifact_bytes_per_day"]) * count(storage["retention_days"])
    ingested_logs = count(logs["bytes_per_day"]) * days
    retained_logs = logs["bytes_per_day"] * count(logs["retention_days"])
    db_bytes = db["data_gib"]*GIB
    backup = db_bytes*db["full_backup_copies"]+db["wal_bytes_per_day"]*db["wal_retention_days"]
    models = {}
    for version,terms in profile["models"].items():
        fields(terms, {"full_downloads_per_period","retained_copies"})
        if version not in sizes:
            raise ValueError("Unrecognized model version: "+version)
        models[version]={"bytes_per_copy":sizes[version],"egress_bytes":sizes[version]*count(terms["full_downloads_per_period"]),
                         "retained_bytes":sizes[version]*count(terms["retained_copies"])}
    model_storage = sum(m["retained_bytes"] for m in models.values())
    model_egress = sum(m["egress_bytes"] for m in models.values())
    # Storage rates are per GiB per 30 days; transfer and ingestion rates are per GiB.
    quantities = {k:(b*days,GIB*30) for k,b in (("database_storage",db_bytes),("backup_storage",backup),
                  ("artifact_storage",retained_artifacts),("model_storage",model_storage),("log_storage",retained_logs))}
    quantities.update(model_egress=(model_egress,GIB),log_ingest=(ingested_logs,GIB))
    vcpu = ram_gib = 0
    for name,spec in profile["hosts"].items():
        if not name.isascii() or not name.isidentifier() or len(name)>50:
            raise ValueError("Invalid host class name")
        fields(spec, {"instances","vcpu_per_host","ram_gib_per_host"})
        n = count(spec["instances"])
        vcpu += n*count(spec["vcpu_per_host"])
        ram_gib += n*count(spec["ram_gib_per_host"])
        if n and (not spec["vcpu_per_host"] or not spec["ram_gib_per_host"]):
            raise ValueError("A provisioned host requires CPU and RAM")
        quantities["host_hour."+name] = (n*days*24,1)
    if any(replicas.values()) and not vcpu:
        raise ValueError("Service replicas require planned host capacity")
    return {"replicas":replicas,"hosts":profile["hosts"],"vcpu":vcpu,"ram_gib":ram_gib,"required_pg_connections":db_needed,
            "pg_connection_headroom":db["max_connections"]-db_needed,"database_bytes":db_bytes,"backup_bytes":backup,
            "artifact_bytes":retained_artifacts,"log_ingested_bytes":ingested_logs,"log_retained_bytes":retained_logs,
            "models":models,"model_egress_bytes":model_egress,"model_retained_bytes":model_storage}, quantities


def estimate(plan):
    fields(plan, {"version","environment","period_days","currency","profiles","regions"})
    if type(plan["version"]) is not int or plan["version"]!=1 or plan["environment"] not in ("staging","production"):
        raise ValueError("Expected a version 1 staging or production planning scenario")
    currency=plan["currency"]
    if not isinstance(currency,str) or len(currency)!=3 or not currency.isascii() or not currency.isalpha() or not currency.isupper():
        raise ValueError("Expected a three-letter uppercase scenario currency")
    days=count(plan["period_days"])
    if not 1 <= days <= 366:
        raise ValueError("Expected one to 366 days")
    namespace=topology(read(ROOT/"config/environment-names.json"),read(ROOT/"config/service-regions.json"),"sizing")
    locs={v["region"]:v for v in namespace["external_name_reservations"] if v["environment"]==plan["environment"]}
    profiles=plan["profiles"]
    if not isinstance(profiles,dict) or not isinstance(plan["regions"],dict) or not plan["regions"] or set(plan["regions"])-locs.keys():
        raise ValueError("Expected explicit registered regions and named workload profiles")
    sizes=catalogue()
    totals={}
    whole=0
    for region,row in plan["regions"].items():
        fields(row, {"profile","budget_micros","rates_micros"})
        name=row["profile"]
        if not isinstance(name,str) or name not in profiles:
            raise ValueError("Unknown workload profile")
        capacity,quantities=resources(profiles[name],sizes,days)
        rates=row["rates_micros"]
        if rates is None:rates={}
        if not isinstance(rates,dict) or set(rates)-quantities.keys():
            raise ValueError("Unknown cost category")
        costs={}
        for key,(numerator,denominator) in quantities.items():
            rate=rates.get(key)
            if rate is not None:rate=count(rate)
            costs[key]=None if numerator and rate is None else (numerator*(rate or 0)+denominator-1)//denominator
        missing=[k for k,v in costs.items() if v is None]
        subtotal=sum(v for v in costs.values() if v is not None)
        budget=row["budget_micros"]
        if budget is not None:budget=count(budget)
        status="unknown"
        if budget is not None and subtotal>budget:status="over_budget"
        elif budget is not None and not missing:status="within_budget"
        whole+=subtotal
        totals[region]={"database":locs[region]["database"],"object_prefix":locs[region]["object_prefix"],"profile":name,
                        "capacity":capacity,"cost_micros":{k:None if v is None else str(v) for k,v in costs.items()},"missing_rates":missing,"known_subtotal_micros":str(subtotal),
                        "total_micros":None if missing else str(subtotal),"budget_micros":None if budget is None else str(budget),"budget_status":status}
    return {"environment":plan["environment"],"currency":currency,"period_days":days,"regions":totals,"known_subtotal_micros":str(whole),
            "total_micros":None if any(r["missing_rates"] for r in totals.values()) else str(whole)}


if __name__=="__main__":
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("scenario",type=Path)
    args=parser.parse_args()
    try:
        print(json.dumps(estimate(read(args.scenario)),indent=2,allow_nan=False))
    except (ValueError,TypeError,KeyError,OSError,AttributeError) as err:
        parser.exit(2,f"Invalid capacity scenario: {err}\n")
