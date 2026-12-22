#!/usr/bin/env python3
"""Verify the pinned Worker supply API without consulting an adjacent checkout."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess

ROOT = Path(__file__).resolve().parents[1]


def check_sharing(server):
    pin=json.loads((ROOT/'config/personal-sharing-api.lock.json').read_bytes())
    commit=pin['producer_commit']
    if (not re.fullmatch('[0-9a-f]{40}',commit) or pin['producer_repository']!='orange-agent-server'
            or pin['source']!='contracts/openapi/personal-sharing.v1.json'
            or pin['snapshot']!='contracts/personal-account/sharing.v1.json'):
        raise ValueError('Invalid owner sharing provenance')
    raw=(ROOT/pin['snapshot']).read_bytes()
    if hashlib.sha256(raw).hexdigest()!=pin['sha256']:
        raise ValueError('Owner sharing schema changed')
    if server and raw!=subprocess.check_output(['git','show',commit+':'+pin['source']],cwd=server):
        raise ValueError('Owner sharing snapshot differs from producer')
    api=json.loads(raw)
    schemas=api['components']['schemas']
    paths=api['paths']
    routes={'/api/v1/auth/desktop-supply-sharing':{'get'},
            '/api/v1/automation/supply-sharing-pairing':{'post','delete'},
            '/network/v1/supply':{'get','post'}}
    if {k:set(v) for k,v in paths.items()}!=routes:
        raise ValueError('Unexpected supply sharing route')
    for key,actions in paths.items():
        if key.startswith('/api/v1/auth/'):
            continue
        if any(v['security']!=[{'OwnerSharingBearer':[]}] for v in actions.values()):
            raise ValueError('Owner grant required')
    op=schemas['Change']['properties']
    if (schemas['OwnerSharingConfirmation']['properties']['scope']!={'const':'supply:sharing'}
            or schemas['OwnerSharingApproval']['properties']['scope']!={'const':'supply:sharing'}
            or op['confirmed']!={'const':True}
            or {s['properties']['action']['const'] for s in op['operation']['oneOf']}!={'grant','publish','withdraw','unlist'}
            or 'peak_price' not in schemas['Source']['required']
            or 'rate_group' not in schemas['Rate']['required']
            or schemas['Terms']['properties']['peak_rate']!={'$ref':'#/components/schemas/Rate'}
            or schemas['Terms']['properties']['rate']!={'$ref':'#/components/schemas/Rate'}
            or any(s.get('additionalProperties') is not False for s in schemas.values())):
        raise ValueError('Grant or visibility semantics changed')
    print('PASS dedicated owner sharing authority and reviewed terms',commit)


def main():
    cli = argparse.ArgumentParser()
    cli.add_argument("--server-repo", type=Path)
    args = cli.parse_args()
    check_sharing(args.server_repo)
    lock = json.loads((ROOT / "config/personal-supply-api.lock.json").read_bytes())
    commit = lock["producer_commit"]
    if (not re.fullmatch("[a-f0-9]{40}", commit)
            or lock["producer_repository"] != "orange-agent-server"
            or lock["source"] != "contracts/openapi/personal-supply.v1.json"
            or lock["snapshot"] != "contracts/personal-account/supply.v1.json"):
        raise ValueError("Invalid supply API source")
    raw = (ROOT / lock["snapshot"]).read_bytes()
    if hashlib.sha256(raw).hexdigest() != lock["sha256"]:
        raise ValueError("Supply snapshot changed")
    if args.server_repo:
        original = subprocess.check_output(["git", "show", commit + ":" + lock["source"]],
                                           cwd=args.server_repo)
        if raw != original:
            raise ValueError("Supply snapshot differs from pinned producer")
    api = json.loads(raw)
    base = "/api/v1/automation/supply"
    paths = api["paths"]
    read = {"SupplyReadBearer": []}
    control = {"SupplyControlBearer": []}
    interrupt = {"SupplyInterruptBearer": []}
    settings = {"SupplySettingsBearer": []}
    statement = {"SupplyStatementBearer": []}
    report=paths[base+"-statement"]
    if set(report)!={"get"} or report["get"]["security"]!=[statement]:
        raise ValueError("Unexpected provider statement authority")
    fields=api["components"]["schemas"]["StatementEntry"]["properties"]
    if set(fields)!={"reference","category","modality","state","recorded_unix","units","eligible_unix","released_unix"}:
        raise ValueError("Unreviewed statement field")
    if api["components"]["schemas"]["SupplyStatement"]["properties"]["withdrawable"]!={"const":False}:
        raise ValueError("Unexpected withdrawal capability")
    if (paths[base]["get"]["security"] != [read, control, interrupt, settings]
            or paths[base + "/{node}/settings"]["put"]["security"] != [settings]
            or paths[base + "/{node}/rates"]["get"]["security"] != [settings]
            or paths[base + "/{node}"]["put"]["security"] != [control, interrupt]):
        raise ValueError("Unreviewed device authority")
    for route, purpose, authority in (("supply", "supply:read", read),
                                       ("supply-control", "supply:manage", control),
                                       ("supply-interrupt", "supply:interrupt", interrupt),
                                       ("supply-settings", "supply:settings", settings),
                                       ("supply-statement", "supply:statement", statement)):
        login = paths["/api/v1/auth/desktop-" + route]
        pairing = paths["/api/v1/automation/" + route + "-pairing"]
        if (set(login) != {"get"} or set(pairing) != {"post", "delete"}
                or any(op["security"] != [authority] for op in pairing.values())):
            raise ValueError("Invalid pairing authority")
        schema = pairing["post"]["requestBody"]["content"]["application/json"]["schema"]
        name = schema["$ref"].split("/")[-1]
        if api["components"]["schemas"][name]["properties"]["scope"] != {"const": purpose}:
            raise ValueError("Unexpected purpose")
    print("PASS personal supply API snapshot and separated grants", commit)


if __name__ == "__main__":
    main()
