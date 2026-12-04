"""Exercise the supplier-floor migration against an actual database created by the previous packaged service."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import uuid
from urllib.parse import unquote,urlsplit

from owned_postgres import database
from platform_package_smoke import listening
from verified_platform_archive import unpack_archive

ROOT=Path(__file__).resolve().parents[1]


def main():
    cli=argparse.ArgumentParser()
    cli.add_argument("--prior",type=Path,required=True)
    cli.add_argument("--prior-sha256",required=True)
    cli.add_argument("--environment",type=Path,required=True)
    cli.add_argument("--current-bin-directory",type=Path)
    args=cli.parse_args()
    environment=args.environment.resolve(strict=True)
    migration=ROOT/"services/control-plane/migrations/0105_provider_minimum_net_rates.sql"
    with unpack_archive(args.prior.resolve(strict=True),args.prior_sha256) as original, database(environment/"database-url","orange_rate_upgrade_") as (_,url),tempfile.TemporaryDirectory() as tmp:
        db=urlsplit(url)
        pg=dict(os.environ,PGHOST=db.hostname,PGPORT=str(db.port or 5432),PGUSER=unquote(db.username or ""),PGPASSWORD=unquote(db.password or ""),PGDATABASE=unquote(db.path[1:]))
        psql=shutil.which("psql") or "/opt/homebrew/opt/postgresql@17/bin/psql"
        cmd=[psql,"-X","-w","-Atq","-v","ON_ERROR_STOP=1"]
        def sql(query,refused=False):
            r=subprocess.run(cmd,input=query,env=pg,text=True,capture_output=True,timeout=30)
            if refused:
                assert r.returncode and "ERROR" in r.stderr
            else:r.check_returncode()
            return r.stdout.strip()
        def api_env(folder):
            storage=Path(tmp)/folder;storage.mkdir(mode=0o700)
            return dict(PATH=os.defpath,ORANGE_ENV="development",DATABASE_URL=url,ORANGE_ARTIFACT_ROOT=str(storage),
                ORANGE_USER_CONFIG_FILE=str(environment/"identity/user-config.json"),ORANGE_USER_BIND="127.0.0.1:0",ORANGE_METRICS_BIND="127.0.0.1:0")
        with listening(original/"bin/orange-user-api",api_env("prior"),"User API"):
            assert sql("SELECT max(version) FROM _sqlx_migrations WHERE success")=="104"
        owner,actor,node,profile,meter,price=[uuid.uuid4().hex for _ in range(6)]
        model=uuid.uuid4().hex
        digest=lambda t:hashlib.sha256(t.encode()).hexdigest()
        sql(f"""INSERT INTO owners(owner_id) VALUES('{owner}');
        INSERT INTO users(user_id,issuer,subject,personal_owner_id) VALUES('{actor}','owned-supplier-fixture','{actor}','{owner}');
        INSERT INTO nodes(node_id,owner_id,environment,region_id,state) VALUES('{node}','{owner}','dev','local-test','offline');
        INSERT INTO model_legacy_profile_pins(execution_profile_id,model_version_id,model_sha256,execution_profile_digest)
        VALUES('{profile}','{model}','{digest(model)}','{digest(profile)}');
        INSERT INTO reviewed_execution_profiles(execution_profile_id,model_version_id,model_sha256,execution_profile_digest)
        SELECT execution_profile_id,model_version_id,model_sha256,execution_profile_digest FROM model_legacy_profile_pins WHERE execution_profile_id='{profile}';
        INSERT INTO trusted_meter_profiles(profile_digest,descriptor) VALUES('{digest(meter)}','{{}}');
        INSERT INTO text_prices(price_version,node_id,execution_profile_id,meter_profile_digest,input_price,output_price,output_limit,fee_bps)
        VALUES('{price}','{node}','{profile}','{digest(meter)}',2000,6000,128,2000);""")
        original_terms=sql(f"SELECT to_jsonb(p)::text FROM text_prices p WHERE price_version='{price}'")
        sql("CREATE TABLE provider_rate_revisions(prior integer);INSERT INTO provider_rate_revisions VALUES(104)")
        sql("BEGIN;\n"+migration.read_text()+"\nCOMMIT;",True)
        assert sql("SELECT to_regclass('provider_rate_locks') IS NULL")=="t" and sql("SELECT prior FROM provider_rate_revisions")=="104"
        sql("DROP TABLE provider_rate_revisions")
        if args.current_bin_directory:
            with listening(args.current_bin_directory.resolve(strict=True)/"orange-user-api",api_env("current"),"User API"):
                assert sql("SELECT max(version) FROM _sqlx_migrations WHERE success")=="105"
        else:
            sql("BEGIN;\n"+migration.read_text()+"\nCOMMIT;")
        assert sql(f"SELECT generation FROM provider_rate_locks WHERE node_id='{node}'")=="0"
        assert sql("SELECT count(*) FROM provider_rate_revisions")=="0"
        def update(rev,a,b):
            return f"""INSERT INTO provider_rate_revisions(node_id,execution_profile_id,modality,revision,owner_id,actor_id,request_key,request_digest,minimum_first,minimum_output)
              VALUES('{node}','{profile}','text',{rev},'{owner}','{actor}','revision-{rev}','{digest(str(rev))}',{a},{b});"""
        def allowed(first,output,fee,kind="text"):
            return sql(f"SELECT provider_rate_allows('{node}','{profile}','{kind}',{first}::bigint,{output}::bigint,{fee})")=="t"
        assert allowed(0,0,10000)
        sql(update(1,1600,4800))
        assert allowed(2000,6000,2000) and not allowed(1999,6000,2000) and not allowed(2000,5999,2000)
        assert allowed(0,0,10000,"transcription")
        sql(update(3,100,100),True)
        assert sql(f"SELECT generation FROM provider_rate_locks WHERE node_id='{node}'")=="1"
        maximum=2**63-1
        sql(update(2,maximum,maximum))
        assert allowed(maximum,maximum,0) and not allowed(maximum,maximum,1)
        sql(update(3,1,0))
        assert not allowed(1,0,1)
        sql(f"SELECT require_provider_rate('{node}','{profile}','text',1,0,1)",True)
        sql("UPDATE provider_rate_revisions SET minimum_first=0",True)
        sql("DELETE FROM provider_rate_revisions",True)
        sql("TRUNCATE provider_rate_revisions",True)
        # The provider setting cannot retroactively change a published price.
        assert sql(f"SELECT to_jsonb(p)::text FROM text_prices p WHERE price_version='{price}'")==original_terms
        result=dict(prior_archive=args.prior_sha256,prior_schema=104,new_migration=105,
                    actual_installed_successor=bool(args.current_bin_directory),migration_sha256=hashlib.sha256(migration.read_bytes()).hexdigest(),
                    rollback=True,historical_prices_unchanged=True,legacy_floor_revisions=0,exact_net_boundary=True,
                    mixed_units_isolated=True,maximum_i64_checked=True,stale_revision_rollback=True,immutable_mutations_rejected=3,
                    model_calls=0,money_operations=0)
        print(json.dumps(result),flush=True)

if __name__=="__main__":
    main()
