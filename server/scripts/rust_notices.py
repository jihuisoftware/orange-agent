"""Verified Cargo registry license texts, checksums and upstream supplements for platform packages."""
import hashlib
import json
import tomllib

def sha(data):return hashlib.sha256(data).hexdigest()

def declaration_supplement(files, directory, package, checksum, meta, source_blob, checked, table):
    """Include a pinned publisher declaration alongside unmodified SPDX references.
    Never infer authorship or silently supply a default for a newly missing file.
    """
    rule=table["sources"][package]
    expression=meta["license"]
    if (rule["crate_sha256"]!=checksum or rule["declared"]!=expression
            or expression.replace("/"," OR ").split(" OR ")!=rule["texts"]
            or "Cargo.toml" not in rule["documents"]):
        raise ValueError("Unexpected declaration or crate checksum: "+package)
    if rule["vcs_commit"] is not None:
        vcs=json.loads((directory/".cargo_vcs_info.json").read_bytes())
        if vcs["git"]["sha1"]!=rule["vcs_commit"]:
            raise ValueError("Publisher commit changed: "+package)
    attachments=[]
    for rel in rule["documents"]:
        if rel not in ("Cargo.toml","COPYRIGHT-RUST.txt","README.md","build.rs","src/lib.rs"):
            raise ValueError("Unexpected publisher declaration file")
        path=directory/rel
        if path.is_symlink() or not path.resolve().is_relative_to(directory.resolve()):
            raise ValueError("Unsafe publisher declaration")
        data=path.read_bytes()
        if sha(data)!=checked["files"][rel]:
            raise ValueError("Damaged publisher declaration: "+package)
        out=f"licenses/declarations/{package}/{rel}.txt"
        files[out]=data
        attachments.append(out)
    for name in rule["texts"]:
        text=table["texts"][name]
        if (text["repository"]!="https://github.com/spdx/license-list-data"
                or text["commit"]!="8a04f0303d95c4f932210b118588c662665bd383"
                or text["upstream_path"]!="text/"+name+".txt"
                or text["local"]!="distribution/notices/rust/spdx-8a04f0303d95/"+name+".txt"):
            raise ValueError("Unexpected license source")
        data=source_blob(text["local"])
        if (sha(data)!=text["sha256"] or
                hashlib.sha1(b"blob "+str(len(data)).encode()+b"\0"+data).hexdigest()!=text["blob"]):
            raise ValueError("Reference license changed: "+name)
        out=f"licenses/spdx/{name}.txt"
        files[out]=data
        attachments.append(out)
    return attachments


def notices(files,vendor,lockfile,source_blob):
    origins=json.loads(source_blob("distribution/notices/rust/provenance.json"))
    inventory=[]
    supplements=json.loads(source_blob("distribution/notices/rust/declared-licenses.json"))
    used=[]
    locked={(entry["name"],entry["version"]):entry.get("checksum") for entry in tomllib.loads(lockfile.decode())["package"] if entry.get("source","").startswith("registry+")}
    for (name,version),checksum in sorted(locked.items()):
        directory=vendor/(name+"-"+version)
        meta=tomllib.loads((directory/"Cargo.toml").read_text())["package"]
        checked=json.loads((directory/".cargo-checksum.json").read_bytes())
        if checked["package"]!=checksum:raise ValueError("Registry provenance mismatch: "+name)
        candidates={p for p in directory.iterdir() if p.is_file() and p.name.upper().startswith(("LICENSE","LICENCE","COPYING","NOTICE"))}
        if meta.get("license-file"):candidates.add(directory/meta["license-file"])
        for extra in directory.iterdir():
            if extra.is_dir() and not extra.is_symlink() and extra.name.lower() in ("licenses","licences"):
                candidates.update(p for p in extra.rglob("*") if p.is_file())
        authors=directory/"AUTHORS"
        if authors.is_file() and authors.read_bytes().startswith(b"LICENSE:"):
            candidates.add(authors)
        included=[]
        for p in sorted(candidates):
            if p.is_symlink() or not p.is_file() or not p.resolve().is_relative_to(directory.resolve()):raise ValueError("Unsafe license source: "+name)
            rel=p.relative_to(directory).as_posix();out=f"licenses/cargo/{name}-{version}/{rel}"
            data=p.read_bytes()
            if sha(data)!=checked["files"].get(rel):raise ValueError("Cargo source notice changed: "+str(p))
            files[out]=data;included.append(out)
        provenance=origins.get(name+"-"+version)
        if provenance:
            for notice in (provenance,*provenance.get("additional_notices",[])):
                if not notice["local"].startswith("distribution/notices/rust/"):raise ValueError("Unexpected upstream notice path")
                source=source_blob(notice["local"])
                vcs=json.loads((directory/".cargo_vcs_info.json").read_bytes())
                if sha(source)!=notice["sha256"] or vcs["git"]["sha1"]!=notice["commit"]:raise ValueError("Upstream notice mismatch")
                if hashlib.sha1(b"blob "+str(len(source)).encode()+b"\0"+source).hexdigest()!=notice["blob"]:raise ValueError("Git notice object mismatch")
                out="licenses/upstream/"+notice["local"].removeprefix("distribution/notices/rust/")
                files[out]=source;included.append(out)
        key=name+"-"+version
        if key in supplements["sources"]:
            included.extend(declaration_supplement(files,directory,key,checksum,meta,source_blob,checked,supplements))
            used.append(key)
        inventory.append({"name":name,"version":version,"registry_checksum":checksum,"declared_license":meta.get("license"),"notice_files":included,"additional_upstream_source":provenance})
    result={"scope":"All registry sources pinned in Cargo.lock, including optional and other-target packages.","packages":inventory,
            "without_packaged_notice":[r["name"]+" "+r["version"] for r in inventory if not r["notice_files"]]}
    if used:
        files["licenses/declarations/provenance.json"]=json.dumps({
            "sources":{key:supplements["sources"][key] for key in used},
            "texts":supplements["texts"],
            "scope":"Publisher manifests, available copyright notices and SPDX reference texts. Reference texts are not upstream copyright assertions or publication clearance."
        },sort_keys=True,indent=2).encode()+b"\n"
        result["source_declaration_supplements"]=used
    files["licenses/inventory.json"]=(json.dumps(result,sort_keys=True,indent=2)+"\n").encode()
    return len(inventory),len(result["without_packaged_notice"])
