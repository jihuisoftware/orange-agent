"""Owned price and test identity rows, without weights, financial activity or external issuers."""
import hashlib
import secrets
import uuid

def digest(text):return hashlib.sha256(text.encode()).hexdigest()
def uid():return uuid.uuid4().hex

def price(sql,owner):
    node,profile,meter,price,model=[uid() for _ in range(5)]
    sql(f"""INSERT INTO nodes(node_id,owner_id,environment,region_id,state) VALUES('{node}','{owner}','dev','local-test','offline');
        INSERT INTO model_legacy_profile_pins(execution_profile_id,model_version_id,model_sha256,execution_profile_digest)
        VALUES('{profile}','{model}','{digest(model)}','{digest(profile)}');
        INSERT INTO reviewed_execution_profiles(execution_profile_id,model_version_id,model_sha256,execution_profile_digest)
        SELECT execution_profile_id,model_version_id,model_sha256,execution_profile_digest FROM model_legacy_profile_pins WHERE execution_profile_id='{profile}';
        INSERT INTO trusted_meter_profiles(profile_digest,descriptor) VALUES('{digest(meter)}','{{}}');
        INSERT INTO text_prices(price_version,node_id,execution_profile_id,meter_profile_digest,input_price,output_price,output_limit,fee_bps)
        VALUES('{price}','{node}','{profile}','{digest(meter)}',2000,6000,128,2000);""")
    return node,profile,price,model

def session(sql,issuer):
    assert "'" not in issuer
    owner,actor=uid(),uid()
    token,csrf=secrets.token_hex(32),secrets.token_hex(32)
    sql(f"""INSERT INTO owners(owner_id) VALUES('{owner}');
        INSERT INTO users(user_id,issuer,subject,personal_owner_id) VALUES('{actor}','{issuer}','{actor}','{owner}');
        INSERT INTO wallets(owner_id) VALUES('{owner}');
        INSERT INTO user_sessions(token_hash,session_id,user_id,csrf_token,auth_time,idle_expires_at,absolute_expires_at)
        SELECT '{digest(token)}','{uid()}','{actor}','{csrf}',t,t+900,t+1800 FROM (SELECT floor(extract(epoch FROM clock_timestamp()))::bigint t)x;""")
    return owner,actor,token
