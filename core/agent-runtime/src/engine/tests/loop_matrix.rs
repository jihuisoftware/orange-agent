//! Model responses are scripted here. Calls use the actual SQLite journal and workspace reader.
use super::*;

#[tokio::test]
async fn no_tool_model_completes_a_run_without_creating_an_effect() {
    let f = Fixture::new();
    let mut j = f.open();
    f.start(&mut j);
    let model = ScriptedModel::new(vec![final_response()]);
    let (_stop, rx) = watch::channel(false);
    let done = f.advance(&mut j, &model, rx.clone()).await.expect("final");
    assert_eq!(done.phase, Phase::Completed);
    assert_eq!(done.invocations, 1);
    drop(j);
    let mut j = f.open();
    assert_eq!(
        f.advance(&mut j, &model, rx)
            .await
            .expect("no automatic replay")
            .phase,
        Phase::Completed
    );
    assert_eq!(model.calls.load(Ordering::SeqCst), 1);
    assert_eq!(
        j.connection
            .query_row("SELECT count(*) FROM operations", [], |r| r
                .get::<_, i64>(0))
            .expect("effects"),
        0
    );
}

#[tokio::test]
async fn repeated_tool_errors_spend_each_step_once_and_stop_at_the_original_budget() {
    let mut f = Fixture::new();
    f.config.max_invocations = 2;
    let mut j = f.open();
    f.start(&mut j);
    let model = ScriptedModel::new(
        (0..2)
            .map(|n| {
                tools(vec![call(
                    &format!("missing-{n}"),
                    "read_file",
                    json!({"path":"missing.txt"}),
                )])
            })
            .collect(),
    );
    let (_stop, rx) = watch::channel(false);
    for _ in 0..2 {
        let intent = f
            .advance(&mut j, &model, rx.clone())
            .await
            .expect("next proposal");
        assert_eq!(intent.pending.len(), 1);
        let op = &intent.pending[0].operation_id;
        j.approve_agent_tool(
            &f.config.owner,
            &f.config.run_id,
            op,
            f.config.deadline_unix - 1,
            &f.grant,
        )
        .expect("approve only this attempt");
        assert_eq!(
            f.advance(&mut j, &model, rx.clone())
                .await
                .expect("record failure")
                .phase,
            Phase::Ready
        );
        assert_eq!(
            j.state(&f.config.owner, op).expect("state").as_deref(),
            Some("failed")
        );
        drop(j);
        j = f.open();
    }
    let end = f.advance(&mut j, &model, rx).await.expect("limited");
    assert_eq!(end.phase, Phase::Limited);
    assert_eq!(end.steps, 4);
    assert_eq!(end.invocations, 2);
    assert_eq!(
        j.connection
            .query_row(
                "SELECT count(*) FROM operations WHERE state='failed' AND context_applied=1",
                [],
                |r| r.get::<_, i64>(0)
            )
            .expect("durable failed results"),
        2
    );
}

#[test]
fn two_owned_runs_can_hold_independent_tool_dispatches_and_complete_only_their_own_files() {
    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .max_blocking_threads(2)
        .build()
        .expect("parallel worker runtime");
    rt.block_on(async {
        let a=Fixture::new();let b=Fixture::new();
        std::fs::write(a.workspace.path().join("note.txt"),"owner A only").expect("write A");
        std::fs::write(b.workspace.path().join("note.txt"),"owner B only").expect("write B");
        let mut left=a.open();let mut right=b.open();a.start(&mut left);b.start(&mut right);
        let model=||ScriptedModel::new(vec![tools(vec![call("same-provider-id","read_file",json!({"path":"note.txt"}))])]);
        let (one,two)=(model(),model());let (_stop,rx)=watch::channel(false);
        let left_op=a.advance(&mut left,&one,rx.clone()).await.expect("A model").pending[0].operation_id.clone();
        let right_op=b.advance(&mut right,&two,rx.clone()).await.expect("B model").pending[0].operation_id.clone();
        assert_ne!(left_op,right_op);
        a.approve(&left);b.approve(&right);
        let readers=[&a,&b].map(|f|rusqlite::Connection::open_with_flags(f.private.path().join("journal.sqlite"),rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY).expect("observer"));
        let mut release=Vec::new();let mut blockers=Vec::new();
        for _ in 0..2{
            let (opened,is_open)=std::sync::mpsc::channel();
            let (go,wait)=std::sync::mpsc::channel();
            blockers.push(tokio::task::spawn_blocking(move||{opened.send(()).expect("slot");wait.recv_timeout(Duration::from_secs(15)).expect("release");}));
            is_open.recv_timeout(Duration::from_secs(4)).expect("occupy dedicated worker");release.push(go);
        }
        let both=async{tokio::join!(a.advance(&mut left,&one,rx.clone()),b.advance(&mut right,&two,rx.clone()))};
        tokio::pin!(both);
        let barrier=async{
            loop{
                if readers.iter().all(|db|db.query_row("SELECT count(*) FROM operations WHERE state='dispatching'",[],|r|r.get::<_,i64>(0)).expect("read dispatches")==1){break;}
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        };
        tokio::select!{_=&mut both=>panic!("readers finished before release"),res=tokio::time::timeout(Duration::from_secs(5),barrier)=>res.expect("two durable outstanding dispatches")}
        for worker in release{worker.send(()).expect("release both");}
        let(l,r)=both.await;assert_eq!(l.expect("read A").phase,Phase::Ready);assert_eq!(r.expect("read B").phase,Phase::Ready);
        for worker in blockers{worker.await.expect("worker drain");}
        for (db,(allowed,forbidden)) in readers.iter().zip([("owner A only","owner B only"),("owner B only","owner A only")]){
            let result:String=db.query_row("SELECT model_result FROM operations WHERE state='succeeded' AND context_applied=1",[],|r|r.get(0)).expect("owner receipt");
            assert!(result.contains(allowed) && !result.contains(forbidden));
        }
    });
}
