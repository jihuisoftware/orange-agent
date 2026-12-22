// Built against each immutable library independently. Only the isolated SQLite migration uses these OS/probe fixtures.
use orange_worker::broker::*;
use std::path::Path;

struct Empty;
impl ResourceProbe for Empty {
    fn inspect<'a>(&'a self,c:&'a ProbeChallenge)->ProbeFuture<'a>{
        Box::pin(async move{Ok(ProbeObservation{
            device_id:c.device_id.clone(),challenge_nonce:c.nonce.clone(),prior_grant_id:c.prior_grant.as_ref().map(|g|g.grant_id.clone()),
            all_managed_tasks_joined:true,all_managed_processes_exited:true,device_probe_available:true,device_healthy:true,evidence_digest:"a".repeat(64)
        })})
    }
}
fn main()->Result<(),Box<dyn std::error::Error>>{
    let args=std::env::args().collect::<Vec<_>>();
    let cfg=BrokerConfig{owner_identity:"migration-owner".into(),devices:vec!["migration-device".into()],approved_profiles:vec![
        ApprovedProfile{id:"legacy-profile".into(),model_sha256:"a".repeat(64),execution_digest:"b".repeat(64)}
    ]};
    let mut b=Broker::open(Path::new(&args[1]),cfg)?;
    match args[2].as_str(){
        "populate"=>{
            let owner=b.register_supervisor(VerifiedPeer::from_verified_os_identity("migration-owner".into(),"migration-test-process-identity".into(),"legacy-instance".into(),"n".repeat(32))?)?;
            tokio::runtime::Builder::new_current_thread().enable_all().build()?.block_on(b.reconcile("migration-device",&Empty))?;
            let req=AcquireRequest{request_id:"prior-local-reserve".into(),profile_id:"legacy-profile".into(),device_id:"migration-device".into(),mode:Holder::Local,remote:None};
            println!("{}",serde_json::to_string(&b.acquire(&owner,&req)?)?);
        }
        "inspect"=>println!("{}",serde_json::to_string(&b.slot("migration-device")?)?),
        _=>return Err("unknown compatibility operation".into()),
    }
    Ok(())
}
