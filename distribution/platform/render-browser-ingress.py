#!/usr/bin/env python3.12
"""Render Apache 2.4 loopback HTTPS vhosts for two independently approved static bundles."""
import argparse
import hashlib
import ipaddress
from urllib.parse import urlsplit
import json
import os
import stat
from pathlib import Path
import re
import sys


def require(ok):
    if not ok:raise ValueError("Invalid browser ingress configuration or static inventory")


def unique(pairs):
    result={}
    for k,v in pairs:
        require(k not in result)
        result[k]=v
    return result


def port(v):
    require(type(v) is int and 1024<=v<=65535)
    return v


def quoted(path):
    value=str(path)
    require(not any(ord(c)<32 or ord(c)==127 for c in value) and "${" not in value)
    return '"'+value.replace('\\','\\\\').replace('"','\\"')+'"'


def bounded(file,limit):
    with os.fdopen(os.open(file,os.O_RDONLY|os.O_NONBLOCK),"rb") as stream:
        require(stat.S_ISREG(os.fstat(stream.fileno()).st_mode))
        raw=stream.read(limit+1)
        require(len(raw)<=limit)
        return raw


def fixed_site(root,surface,pin):
    require(isinstance(pin,str) and re.fullmatch(r"[a-f0-9]{64}",pin))
    raw=bounded(root/"manifest.json",1024**2)
    require(hashlib.sha256(raw).hexdigest()==pin)
    manifest=json.loads(raw,object_pairs_hook=unique)
    require(manifest["schema"]=="orange-static-release-v1" and manifest["surface"]==surface)
    site=root/"site"
    expected={k:v for k,v in manifest["sha256"].items() if k.startswith("site/")}
    seen=set()
    require(site.is_dir() and not site.is_symlink())
    for item in site.rglob("*"):
        require(not item.is_symlink())
        if item.is_dir():continue
        name=item.relative_to(root).as_posix()
        require(item.is_file() and name in expected)
        with item.open("rb") as file:require(hashlib.file_digest(file,"sha256").hexdigest()==expected[name])
        seen.add(name)
    require("site/index.html" in seen and seen==expected.keys())
    return site


def object_origin(file):
    data=bounded(file,4096)
    spec=json.loads(data,object_pairs_hook=unique)
    require(set(spec)=={"version","origin"} and type(spec["version"]) is int and spec["version"]==1)
    origin=spec["origin"]
    if origin is None:return ""
    require(isinstance(origin,str) and re.fullmatch(r"https?://[a-z0-9.\[\]:-]+",origin))
    url=urlsplit(origin)
    require(url.hostname and url.scheme in ("http","https") and url.username is None)
    host=url.hostname
    if ":" in host:host="["+str(ipaddress.IPv6Address(host))+"]"
    else:require(all(re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?",part) for part in host.split(".")))
    require(url.scheme=="https" or host in ("127.0.0.1","[::1]"))
    require(origin==url.scheme+"://"+host+((":"+str(url.port)) if url.port not in (None,443 if url.scheme=="https" else 80) else ""))
    return " "+origin


def render(config):
    raw=bounded(config,65536)
    spec=json.loads(raw,object_pairs_hook=unique)
    require(set(spec)=={"version","environment","web","admin"} and type(spec["version"]) is int and spec["version"]==1 and spec["environment"]=="development")
    used=set()
    paths={}
    for surface in ("web","admin"):
        entry=spec[surface]
        fields={"https_port","api_port","release_dir","manifest_sha256","certificate","private_key"}
        require(isinstance(entry,dict) and fields<=set(entry)<=fields|({"object_config"} if surface=="web" else set()))
        for key in ("https_port","api_port"):
            value=port(entry[key]);require(value not in used);used.add(value)
        resolved=[]
        for name in ("release_dir","certificate","private_key"):
            value=entry[name];require(isinstance(value,str) and value)
            path=(config.parent/value).resolve(strict=True);quoted(path);resolved.append(path)
        root,cert,key=resolved
        require(cert.is_file() and key.is_file() and cert!=key)
        paths[surface]=(fixed_site(root,surface,entry["manifest_sha256"]),cert,key)
    for _,cert,key in paths.values():
        require(not any(file.is_relative_to(site) for file in (cert,key) for site,_,_ in paths.values()))
    override=None
    if "object_config" in spec["web"]:
        override=(config.parent/spec["web"]["object_config"]).resolve(strict=True)
        require(override.is_file() and not any(override.is_relative_to(site) or override in (cert,key) for site,cert,key in paths.values()))
    storage=object_origin(override or paths["web"][0]/"artifact-download.json")
    lines=["# Generated local Orange Agent HTTPS routing.","ProxyRequests Off","TraceEnable Off"]
    for surface in ("web","admin"):
        entry=spec[surface];front=entry["https_port"];back=entry["api_port"]
        public=surface=="web"
        namespace="/api/v1/" if public else "/admin/v1/"
        site,cert,key=paths[surface]
        other="admin" if public else "user"
        # Cookie scope is host-wide even for distinct HTTPS ports.
        mapping=f'http://127.0.0.1:{back}{namespace}'
        lines.extend([
            f"Listen 127.0.0.1:{front}",f"<VirtualHost 127.0.0.1:{front}>",
            f"ServerName 127.0.0.1:{front}","SSLEngine on","SSLProtocol all -SSLv3 -TLSv1 -TLSv1.1",
            f"SSLCertificateFile {quoted(cert)}",f"SSLCertificateKeyFile {quoted(key)}",
            f"DocumentRoot {quoted(site)}","ProxyPreserveHost Off","ProxyErrorOverride Off",
            "RewriteEngine On",f"RewriteCond %{{HTTP_HOST}} !^127\\.0\\.0\\.1:{front}$",
            "RewriteRule ^ - [R=421,L]",
            "RewriteRule ^/?(?:livez|readyz|metrics|metadata)(?:/|$) - [R=404,L]",
            f"RewriteCond %{{REQUEST_URI}} !^{namespace}",
            "RewriteRule ^/?(?:api|admin)/v[0-9]+(?:/|$) - [R=404,L]",
            "RewriteRule ^/?artifact-download\\.json/ - [R=404,L]",
            ("RewriteRule ^/?admin(?:/|$) - [R=404,L]" if public else "RewriteRule ^/?api(?:/|$) - [R=404,L]"),
            f"ProxyPass {namespace} {mapping}"+(" upgrade=websocket" if public else ""),
            f"ProxyPassReverse {namespace} {mapping}",f'<Location "{namespace}">',
            *["RequestHeader unset "+field for field in ("Proxy","Proxy-Authorization","Forwarded","X-Forwarded-For","X-Forwarded-Host","X-Forwarded-Proto")],
            f'RequestHeader edit* Cookie "(^|;)[[:blank:]]*__Host-orange-{other}(?:-flow)?=[^;]*" ""',
            'RequestHeader edit Cookie "^[;[:blank:]]+" ""',
            '''RequestHeader unset Cookie "expr=-z req('Cookie')"''',
            *([] if public else ["RequestHeader unset Authorization"]),
            "</Location>",
            *([f'Alias "/artifact-download.json" {quoted(override)}',
                '<LocationMatch "^/artifact-download\\.json$">','Require all granted','Header always set Cache-Control "no-store"','</LocationMatch>'] if public and override else []),
            'Header always set X-Content-Type-Options "nosniff"',
            'Header always set Referrer-Policy "no-referrer"',
            f"""Header always set Content-Security-Policy "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; connect-src 'self' wss://127.0.0.1:{front}{storage if public else ''}; object-src 'none'; frame-ancestors 'none'; base-uri 'self'" """.strip(),
            f"<Directory {quoted(site)}>","Require all granted","AllowOverride None","Options -Indexes -ExecCGI -Includes +FollowSymLinks",
            "DirectoryIndex index.html","RewriteEngine On","RewriteCond %{REQUEST_FILENAME} !-f","RewriteCond %{REQUEST_FILENAME} !-d",
            "RewriteRule ^(?!assets/)(?!.*\\.[^/]+$).* index.html [END]","</Directory>","</VirtualHost>",
        ])
    return "\n".join(lines)+"\n"


if __name__=="__main__":
    cli=argparse.ArgumentParser(description=__doc__);cli.add_argument("config",type=Path)
    try:sys.stdout.write(render(cli.parse_args().config.resolve(strict=True)))
    except (KeyError,ValueError,OSError,TypeError):sys.exit("Invalid browser ingress configuration or static inventory")
