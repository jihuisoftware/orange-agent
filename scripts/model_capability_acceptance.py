"""Client and transport checks over complete, public capability records, without making model calls."""
import copy
import hashlib
import json
import subprocess

def verify(tool,output,receipts,node,root):
    capabilities={};failures=0
    def rehash(d):
        canonical=json.dumps(d["descriptor"],ensure_ascii=False,sort_keys=True,separators=(",",":")).encode()
        return hashlib.sha256(b"orange-request-v1\0orange.model-capabilities.v1\0"+canonical).hexdigest()
    for version,manifest in receipts.items():
        record=output("capabilities",version)
        desc=record["descriptor"];sha=record["capability_sha256"]
        assert record["schema_version"]==1 and sha==rehash(record)
        assert desc["manifest_sha256"]==manifest["manifest_sha256"] and desc["runtime"]==manifest["manifest"]["runtime"] and desc["interface"]==manifest["manifest"]["interface"]
        assert output("verify-capabilities",version,data=json.dumps(record).encode())=={"model_version":version,"verified_capability_sha256":sha}
        capabilities[version]=record
        changed=copy.deepcopy(record);changed["descriptor"]["protocols"][-1]["admission"]="public_available"
        changed["capability_sha256"]=rehash(changed)
        extra=copy.deepcopy(record);extra["descriptor"]["direct_worker_url"]="unexpected"
        invalid=[json.dumps(v).encode() for v in (changed,extra,{**record,"schema_version":2})]
        invalid.append(json.dumps(record).replace('"schema_version": 1','"schema_version": 1,"schema_version": 1',1).encode())
        for raw in invalid:
            r=subprocess.run([tool,"verify-capabilities",version],input=raw,capture_output=True,timeout=15)
            assert r.returncode and not r.stdout,"Invalid capability accepted"
            failures+=1
    assert subprocess.check_output([node,"--version"],text=True).strip()=="v22.23.2"
    wire=json.loads(subprocess.check_output([node,root/"scripts/check-model-capabilities-wire.mjs"],input=json.dumps(capabilities).encode()))
    assert wire["verified_versions"]==4 and wire["profiles"]==["MP-01","MP-02","MP-03","MP-04"]
    return capabilities,dict(rust_python_node_versions=4,refused_capabilities=failures,profiles=wire["profiles"],template_sha256=wire["template_sha256"])
