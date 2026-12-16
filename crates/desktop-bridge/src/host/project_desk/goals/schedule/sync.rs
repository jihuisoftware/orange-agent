//! Foreground observation of a separately submitted job. No transfer, commit,
//! deletion, model call or new pairing is available through this interface.
use super::*;
use crate::host::owned_node::project;

#[derive(Clone)]
pub(crate) struct Watch {
    session: String,
    revision: String,
    confirmation: String,
}

struct Permit(Arc<AtomicBool>);
impl Permit {
    fn acquire(flag: Arc<AtomicBool>) -> Result<Self> {
        flag.compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
            .map_err(|_| failure("PROJECT_SYNC_BUSY"))?;
        Ok(Self(flag))
    }
}
impl Drop for Permit {
    fn drop(&mut self) {
        self.0.store(false, Ordering::Release);
    }
}

impl Watch {
    // Check the current pairing, goal and observation proof before the GET
    // and again in the transaction that would persist its response.
    pub(in crate::host) fn check(&self, h: &mut Host, scope: &HostWorkspaceRef) -> Result<String> {
        let conn = db(&h.root)?;
        self.check_in(h, scope, &conn)
    }
    pub(in crate::host) fn check_in(
        &self,
        h: &mut Host,
        scope: &HostWorkspaceRef,
        conn: &Connection,
    ) -> Result<String> {
        let access = grant(h, scope)?;
        let desk = session(h, &self.session, scope)?;
        if desk.wire.is_none() {
            return Err(failure("DESK_BUSY"));
        }
        let g = read(conn, scope, &access)?
            .filter(|g| g.revision == self.revision && g.linux_required)
            .ok_or_else(changed)?;
        let remote = remote::status(conn, &g)?.ok_or_else(changed)?;
        let plan =
            linked_view(&g, &self.session, runs::now()?, Some(&remote))?.ok_or_else(changed)?;
        if plan.confirmation != self.confirmation
            || plan.next.as_deref() != Some("sync")
            || g.remote_id.as_ref() != Some(&remote.id)
            || !valid_id(&remote.id)
        {
            return Err(changed());
        }
        Ok(remote.id)
    }
}

pub(crate) async fn refresh(
    handle: String,
    scope: HostWorkspaceRef,
    session_id: String,
    revision: String,
    confirmation: String,
) -> Result<View> {
    let watch = Watch {
        session: session_id.clone(),
        revision: revision.clone(),
        confirmation,
    };
    let (original, _permit) = {
        let (h, s, w) = (handle.clone(), scope.clone(), watch.clone());
        crate::actor::call(handle.clone(), move |registry, _| {
            let host = registry.current(&h)?;
            let id = w.check(host, &s)?;
            let permit = Permit::acquire(session(host, &w.session, &s)?.syncing.clone())?;
            Ok((id, permit))
        })
        .await?
    };
    project::act(
        handle.clone(),
        original.clone(),
        Some(scope.clone()),
        project::Action::Watch(watch),
    )
    .await?;
    crate::actor::call(handle.clone(), move |registry, _| {
        let host = registry.current(&handle)?;
        let access = grant(host, &scope)?;
        let conn = db(&host.root)?;
        let desk = session(host, &session_id, &scope)?;
        let g = read(&conn, &scope, &access)?
            .filter(|g| g.revision == revision && g.remote_id.as_ref() == Some(&original))
            .ok_or_else(changed)?;
        g.view(&conn, desk.review.as_ref(), &session_id)
    })
    .await
}

#[test]
fn concurrent_reads_are_fenced_and_transport_failure_releases_the_slot() {
    let active = Arc::new(AtomicBool::new(false));
    let claim = Permit::acquire(active.clone()).expect("slot");
    assert!(Permit::acquire(active.clone()).is_err());
    drop(claim);
    assert!(Permit::acquire(active).is_ok());
}
