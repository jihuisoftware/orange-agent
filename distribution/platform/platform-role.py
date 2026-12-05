#!/usr/bin/env python3.12
"""Run an explicitly configured service from a verified local platform distribution."""
import argparse
import ipaddress
import json
import os
from pathlib import Path
import stat
import subprocess
import sys

API = {"user-api":("ORANGE_USER_BIND","ORANGE_USER_CONFIG_FILE"), "admin-api":("ORANGE_ADMIN_BIND","ORANGE_ADMIN_CONFIG_FILE")}
GATEWAYS = {"worker-gateway":("ORANGE_WORKER_GATEWAY_BIND","ORANGE_WORKER_GATEWAY_CONFIG"),
            "cloud-host-gateway":("ORANGE_CLOUD_HOST_BIND","ORANGE_CLOUD_HOST_TLS_DIR")}
ROLES = {*API,*GATEWAYS,"cloud-host-node","worker"}


def check(ok,message):
    if not ok:raise ValueError(message)


def unique(pairs):
    result = {}
    for key,value in pairs:
        check(key not in result,"duplicate configuration field")
        result[key]=value
    return result


def read_file(path,limit,private=False):
    fd=os.open(path,os.O_RDONLY|os.O_NONBLOCK|(os.O_NOFOLLOW if private else 0))
    with os.fdopen(fd,"rb") as stream:
        info=os.fstat(fd)
        check(stat.S_ISREG(info.st_mode) and info.st_size<=limit,"invalid configuration file")
        if private:
            check(info.st_uid==os.geteuid() and not info.st_mode&0o077 and info.st_nlink==1,"private service credential required")
        data=stream.read(limit+1)
        check(len(data)<=limit,"configuration too large")
        return data


def path_at(parent,value):
    check(isinstance(value,str) and value and not any(ord(c)<32 or ord(c)==127 for c in value),"invalid file reference")
    return os.path.abspath(parent/value)


def binding(value):
    check(isinstance(value,str),"expected loopback listener")
    address,sep,port=value.rpartition(":")
    check(sep and port.isascii() and port.isdecimal() and len(port)<=5 and 1<=int(port)<=65535,"invalid listener port")
    ipv6=address.startswith("[") and address.endswith("]")
    address=ipaddress.ip_address(address[1:-1] if ipv6 else address)
    check(address.is_loopback and ipv6==(address.version==6),"loopback listener required")
    return f"[{address}]:{int(port)}" if ipv6 else f"{address}:{int(port)}"


def plan(file):
    document=json.loads(read_file(file,65536),object_pairs_hook=unique)
    check(isinstance(document,dict) and set(document)=={"version","environment","roles"} and type(document["version"]) is int and
          document["version"]==1 and document["environment"]=="development","invalid development deployment")
    roles=document["roles"]
    check(isinstance(roles,dict) and roles and not set(roles)-ROLES,"unknown or empty role selection")
    processes={}
    listeners={}
    shared_gateway=None
    for role,spec in roles.items():
        check(isinstance(spec,dict),"invalid role configuration")
        keys={"config_file"}
        optional=set()
        if role in API:
            keys={"database_url_file","identity_file","bind"}
        elif role in GATEWAYS:
            keys={"database_url_file","tls","bind"}
            if role=="worker-gateway":
                keys.add("placement")
                check(spec.get("placement") in ("user-api","standalone"),"invalid worker gateway placement")
                if spec["placement"]=="user-api":keys.remove("database_url_file")
        if role in ("user-api","worker-gateway","cloud-host-gateway"):optional={"artifact_root","artifact_s3_config"}
        extras=optional|({"metrics_bind"} if role in API else set())
        if role in ("user-api",*GATEWAYS) and "database_url_file" in keys:
            extras.add("schema_mode")
        check(keys<=set(spec)<=keys|extras and len(optional&set(spec))<=1,"incomplete or conflicting role configuration")
        env={"ORANGE_ENV":"development","PATH":os.defpath}
        if "schema_mode" in spec:
            check(spec["schema_mode"] in ("apply","verify"),"invalid service schema mode")
            env["ORANGE_SERVICE_SCHEMA_MODE"]=spec["schema_mode"]
        args=[]
        if "bind" in keys:
            addr=binding(spec["bind"])
            check(addr not in listeners.values(),"duplicate listener")
            listeners[role]=addr
        if "metrics_bind" in spec:
            observation=binding(spec["metrics_bind"])
            check(observation not in listeners.values(),"duplicate observer listener")
            listeners[role+"-observer"]=observation
            env["ORANGE_METRICS_BIND"]=observation
        if role in API or role in GATEWAYS:
            bind,config=(API|GATEWAYS)[role]
            env[bind]=addr
            env[config]=path_at(file.parent,spec["identity_file" if role in API else "tls"])
            for field in optional&set(spec):
                prefix="ORANGE_CLOUD_HOST_" if role=="cloud-host-gateway" else "ORANGE_"
                env[prefix+field.upper()]=path_at(file.parent,spec[field])
            if role=="worker-gateway" and spec["placement"]=="user-api":
                check("user-api" in roles and not optional&set(spec),"co-hosted gateway uses the user API storage and database")
                shared_gateway={bind:env[bind],config:env[config]}
                continue
            env["ORANGE_DATABASE_URL_FILE"]=path_at(file.parent,spec["database_url_file"])
        elif role=="worker":args.append(path_at(file.parent,spec["config_file"]))
        else:env["ORANGE_CLOUD_HOST_CONFIG"]=path_at(file.parent,spec["config_file"])
        processes[role]=(env,args)
    if "user-api" in processes and "admin-api" in processes:
        check(processes["user-api"][0]["ORANGE_USER_CONFIG_FILE"]!=processes["admin-api"][0]["ORANGE_ADMIN_CONFIG_FILE"],"distinct OIDC identities required")
    if shared_gateway:processes["user-api"][0].update(shared_gateway)
    return processes,listeners


def unit_arg(value):
    check(not any(ord(c)<32 or ord(c)==127 for c in value),"invalid service path")
    return '"'+value.replace('\\','\\\\').replace('"','\\"').replace('%','%%').replace('$','$$')+'"'


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action",choices=["describe","run","systemd"])
    parser.add_argument("config",type=Path)
    parser.add_argument("role",nargs="?",choices=sorted(ROLES))
    args=parser.parse_args()
    file=args.config.absolute()
    processes,listeners=plan(file)
    if args.action=="describe":
        check(args.role is None,"describe applies to the whole deployment")
        print(json.dumps({"environment":"development","processes":sorted(processes),"listeners":listeners,
                         "cohosted_worker_gateway":"worker-gateway" in listeners and "worker-gateway" not in processes}))
        return
    check(args.role in processes,"select a configured independently running role")
    tool=Path(__file__).absolute()
    if args.action=="systemd":
        command=[sys.executable,"-I",str(tool),"run",str(file),args.role]
        print("[Unit]\nDescription=Orange Agent "+args.role+"\nStartLimitIntervalSec=60\nStartLimitBurst=3\n\n"
              "[Service]\nType=exec\nExecStart="+" ".join(map(unit_arg,command))+"\nKillSignal=SIGINT\n"
              "Restart=on-failure\nRestartSec=3\nUMask=0077\n\n[Install]\nWantedBy=default.target")
        return
    bundle=tool.resolve().parent
    subprocess.run([sys.executable,"-I",bundle/"verify.py"],cwd=bundle,env={"PATH":os.defpath},stdout=subprocess.DEVNULL,check=True)
    env,argv=processes[args.role]
    if args.role in GATEWAYS:
        url=read_file(env.pop("ORANGE_DATABASE_URL_FILE"),16384,private=True).decode().strip()
        check(url.startswith(("postgresql:","postgres:")) and "\0" not in url,"invalid database reference")
        env["DATABASE_URL"]=url
    os.umask(0o077)
    binary=bundle/"bin"/("orange-"+args.role)
    os.execve(binary,[str(binary),*argv],env)


if __name__=="__main__":
    try:main()
    except (ValueError,OSError,subprocess.SubprocessError):
        # Configuration field values and file names can contain credentials.
        sys.exit("Deployment configuration or package verification failed.")
