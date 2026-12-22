
// This extra test fixture drives the unmodified, preceding broker implementation and its bounded driver/probe substitutes.
#[cfg(unix)]
#[tokio::test]
async fn create_prior_group_for_external_receipt_inspection(){
    let path=std::path::PathBuf::from(std::env::var_os("ORANGE_TEST_GROUP_RECEIPT_JOURNAL").expect("private fixture path"));
    let mode=std::env::var("ORANGE_TEST_GROUP_RECEIPT_PHASE").expect("known test phase");
    let devices=ids(2);
    let (digest,fit)=fit_fixture(&devices);
    let owner=format!("unix-uid-{}",rustix::process::geteuid().as_raw());
    let mut cfg=config(&devices);cfg.owner_identity=owner.clone();
    let policy=ApprovedGpuGroup{profile_id:"group".into(),requirements_sha256:digest};
    let mut broker=Broker::open_with_gpu_groups(&path,cfg,vec![policy]).expect("prior library");
    let supervisor=broker.register_supervisor(VerifiedPeer::from_verified_os_identity(owner,format!("fixture-prior-process-{mode}"),format!("prior-{mode}"),"f".repeat(32)).expect("fixture OS context")).expect("original owner");
    if mode=="initialize"{
        for d in &devices {broker.reconcile(d,&Probe::new(None)).await.expect("initial probe substitute");}
        let original=reserved(broker.reserve_local_gpu_group(&supervisor,"wanted","group",&fit).expect("prior group"));
        assert!(matches!(broker.reserve_local_gpu_group(&supervisor,"busy","group",&fit),Ok(GroupAcquire::Busy)));
        broker.begin_local_group_drain(&supervisor,&original.group_id).expect("drain");
        assert!(broker.reconcile_gpu_group(&original.group_id,&Probe::new(Some(devices[1].clone()))).await.is_err());
    }else{
        assert_eq!(mode,"release");
        broker.reconcile(&devices[0],&Probe::new(None)).await.expect("new complete probe round");
        let later=broker.acquire(&supervisor,&single(&devices[0],"later","single")).expect("other allocation");
        assert!(matches!(later,AcquireResult::Reserved{..}));
    }
}
