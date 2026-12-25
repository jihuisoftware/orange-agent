use super::*;
use crate::{
    api::host::{ModelCacheView, ModelServiceView},
    service::{Client, Settings, cache_error},
};
use orange_model_runtime::cache::{CacheError, CacheState, ModelCache, StagingCleanup};

impl HostRegistry {
    async fn configure_service(
        &mut self,
        handle: &str,
        contents: &Path,
        ipc: &Path,
        os: &str,
    ) -> Result<ModelServiceView, BridgeError> {
        let signals = self.signals.clone();
        let host = self.current(handle)?;
        if let Some(client) = &host.service {
            if contents.canonicalize().ok().as_ref() != Some(&client.settings().bundle.contents)
                || ipc.canonicalize().ok().as_ref() != Some(&client.settings().ipc)
            {
                return Err(failure("MODEL_SERVICE_CONTEXT_CHANGED"));
            }
            return client.view();
        }
        let settings = Settings::prepare(
            &host.root,
            contents,
            ipc,
            os,
            &host.view.runtime_source_commit,
        )?;
        // Preflight both managed directories before a process can start. The
        // connection path still rechecks the actual profile and socket roots.
        for directory in [&settings.ipc, &settings.root] {
            #[cfg(target_os = "macos")]
            let reserved = host.journal.reserve_sandbox_directory(directory);
            #[cfg(not(target_os = "macos"))]
            let reserved = host.journal.reserve_private_directory(directory);
            reserved.map_err(workspace_error)?;
        }
        let client = Client::new(settings, false)?;
        client.installed(client.selected()?.check_installed().await?)?;
        let view = client.view()?;
        signals
            .lock()
            .map_err(|_| failure("HOST_INTERNAL"))?
            .service = Some(client.clone());
        host.service = Some(client);
        Ok(view)
    }
    fn service(&mut self, handle: &str) -> Result<Client, BridgeError> {
        self.current(handle)?
            .service
            .clone()
            .ok_or_else(|| failure("MODEL_SERVICE_NOT_CONFIGURED"))
    }
    async fn import_selected_model(
        &mut self,
        handle: &str,
        path: &Path,
        cancel: tokio::sync::watch::Receiver<bool>,
    ) -> Result<ModelServiceView, BridgeError> {
        let service = self.service(handle)?;
        if !matches!(service.view()?.phase.as_str(), "idle" | "stopped") {
            return Err(failure("MODEL_SERVICE_BUSY"));
        }
        let settings = service.selected()?;
        super::resources::admit(&settings.cache, settings.bundle.model_bytes)?;
        let cache =
            ModelCache::new(&settings.cache, 2 * 1024 * 1024 * 1024).map_err(cache_error)?;
        cache
            .import_file_with_cancel(&settings.bundle.spec()?, path, cancel)
            .await
            .map_err(cache_error)?;
        service.installed(true)?;
        service.view()
    }
    async fn start_service(
        &mut self,
        handle: &str,
        request: &str,
    ) -> Result<ModelServiceView, BridgeError> {
        let service = self.service(handle)?;
        if self
            .signals
            .lock()
            .map_err(|_| failure("HOST_INTERNAL"))?
            .vision
            .as_ref()
            .is_some_and(|(_, s)| s.receiver_count() != 0)
        {
            return Err(failure("MODEL_SERVICE_BUSY"));
        }
        let installed = match service.selected()?.verified_weight().await {
            Ok(value) => value,
            Err(error) => {
                service.installed(false)?;
                return Err(error);
            }
        };
        let Some(weight) = installed else {
            service.installed(false)?;
            return Err(failure("MODEL_NOT_INSTALLED"));
        };
        service.installed(true)?;
        let view = service.start(request, weight).await?;
        if view.phase == "ready" {
            let root = service.settings().root.clone();
            self.connect_managed_gateway(handle, &root).await?;
        }
        Ok(view)
    }
    async fn connect_managed_gateway(
        &mut self,
        handle: &str,
        root: &Path,
    ) -> Result<(), BridgeError> {
        self.connect_model(handle, root).await?;
        Ok(())
    }
    async fn stop_service(
        &mut self,
        handle: &str,
        instance: &str,
    ) -> Result<ModelServiceView, BridgeError> {
        let service = self.service(handle)?;
        let view = service.view()?;
        if view.instance_id.as_deref() != Some(instance) {
            return Err(failure("MODEL_INSTANCE_CHANGED"));
        }
        let runs = self
            .signals
            .lock()
            .map_err(|_| failure("HOST_INTERNAL"))?
            .runs
            .keys()
            .cloned()
            .collect::<Vec<_>>();
        let host = self.current(handle)?;
        for run in runs {
            let view = host
                .journal
                .agent_view(LOCAL_OWNER, &run)
                .map_err(|_| failure("RUN_STORAGE_UNAVAILABLE"))?;
            if matches!(
                view.phase,
                orange_agent_runtime::engine::Phase::Ready
                    | orange_agent_runtime::engine::Phase::ModelPending
                    | orange_agent_runtime::engine::Phase::ToolsPending
                    | orange_agent_runtime::engine::Phase::AwaitingUser
            ) {
                host.journal
                    .cancel_agent_run(LOCAL_OWNER, &run)
                    .map_err(|_| failure("RUN_STORAGE_UNAVAILABLE"))?;
            }
        }
        self.current(handle)?.txt = None;
        self.current(handle)?.model = None;
        service.stop(instance).await
    }
}
pub(crate) async fn choose_model(
    handle: String,
    expected: String,
    name: String,
) -> Result<ModelServiceView, BridgeError> {
    crate::actor::call(handle.clone(), move |registry, rt| {
        let client = registry.service(&handle)?;
        if !matches!(client.view()?.phase.as_str(), "idle" | "stopped") {
            return Err(failure("MODEL_SERVICE_BUSY"));
        }
        let mut next = client.settings().clone();
        next.bundle = next.bundle.for_file(&name)?;
        let installed = rt.block_on(next.check_installed())?;
        let signals = registry.signals.clone();
        let host = registry.current(&handle)?;
        let guard = signals.lock().map_err(|_| failure("HOST_INTERNAL"))?;
        if !guard.imports.is_empty() {
            return Err(failure("MODEL_SERVICE_BUSY"));
        }
        let view = client.choose(&expected, &name, installed)?;
        host.txt = None;
        host.model = None;
        Ok(view)
    })
    .await
}
pub(crate) async fn configure_model_service(
    handle: String,
    contents: String,
    ipc: String,
    os: String,
) -> Result<ModelServiceView, BridgeError> {
    crate::actor::call(handle.clone(), move |host, rt| {
        rt.block_on(host.configure_service(&handle, Path::new(&contents), Path::new(&ipc), &os))
    })
    .await
}
pub(crate) async fn inspect_model_service(handle: String) -> Result<ModelServiceView, BridgeError> {
    crate::actor::model_service(&handle)?.view()
}
pub(crate) async fn inspect_model_cache(handle: String) -> Result<ModelCacheView, BridgeError> {
    inspect_local_model_file(handle, None).await
}

/// Read only one of the two bundle-pinned weights. Never select or install it.
pub(crate) async fn inspect_local_model_file(
    handle: String,
    file: Option<String>,
) -> Result<ModelCacheView, BridgeError> {
    let client = crate::actor::model_service(&handle)?;
    let settings = client.settings();
    let current = client.selected()?.bundle;
    let selected = current.model_sha.clone();
    let bundle = match file {
        Some(file) => settings.bundle.for_file(&file)?,
        None => current,
    };
    let state = ModelCache::observe(&settings.cache, &bundle.spec()?)
        .await
        .map_err(cache_error)?;
    // Hashing may have outlived the initiating host handle.
    if crate::actor::model_service(&handle)?
        .selected()?
        .bundle
        .model_sha
        != selected
    {
        return Err(failure("MODEL_SERVICE_CHANGED"));
    }
    Ok(ModelCacheView {
        state: match state.state {
            CacheState::Absent => "absent",
            CacheState::Staged => "staged",
            CacheState::Verified => "verified",
            CacheState::Invalid => "invalid",
        }
        .into(),
        sha256: state.sha256,
        expected_bytes: state.expected_bytes.to_string(),
        download_staging_bytes: state.download_staging_bytes.map(|v| v.to_string()),
        import_staging_bytes: state.import_staging_bytes.map(|v| v.to_string()),
        read_lease_observed: state.read_lease_observed,
    })
}
pub(crate) async fn discard_model_staging(handle: String) -> Result<ModelCacheView, BridgeError> {
    let current = handle.clone();
    crate::actor::call(handle.clone(), move |host, _| {
        let client = host.service(&current)?;
        let settings = client.selected()?;
        let cache =
            ModelCache::new(&settings.cache, 2 * 1024 * 1024 * 1024).map_err(cache_error)?;
        match cache
            .discard_staging(&settings.bundle.spec()?)
            .map_err(cache_error)?
        {
            StagingCleanup::Released { .. } => Ok(()),
            StagingCleanup::RetainedForSubscribers | StagingCleanup::WriterBusy => {
                Err(failure("MODEL_CACHE_BUSY"))
            }
        }
    })
    .await?;
    inspect_model_cache(handle).await
}
pub(crate) async fn current_model_connection(
    handle: String,
) -> Result<crate::api::host::ModelConnectionView, BridgeError> {
    crate::actor::call(handle.clone(), move |host, rt| {
        let service = host.service(&handle)?;
        if !service.ready() {
            return Err(failure("MODEL_SERVICE_UNAVAILABLE"));
        }
        if host.current(&handle)?.model.is_none() {
            rt.block_on(host.connect_managed_gateway(&handle, &service.settings().root))?;
        }
        host.current(&handle)?
            .model
            .as_ref()
            .map(|model| model.view.clone())
            .ok_or_else(|| failure("MODEL_NOT_CONFIGURED"))
    })
    .await
}
pub(crate) async fn cancel_model_start(
    handle: String,
    request: String,
) -> Result<ModelServiceView, BridgeError> {
    let client = crate::actor::model_service(&handle)?;
    if let Some(instance) = client.cancel_request(&request)? {
        stop_model_service(handle, instance).await
    } else {
        client.view()
    }
}
pub(crate) async fn import_model(
    handle: String,
    operation: String,
    path: String,
) -> Result<ModelServiceView, BridgeError> {
    let cancel = crate::actor::import_signal(&handle, &operation, &path)?;
    crate::actor::call(handle.clone(), move |host, rt| {
        rt.block_on(host.import_selected_model(&handle, Path::new(&path), cancel))
    })
    .await
}
pub(crate) async fn download_model(
    handle: String,
    operation: String,
) -> Result<ModelServiceView, BridgeError> {
    let cancelled = crate::actor::download_signal(&handle, &operation)?;
    let checked = handle.clone();
    let client = crate::actor::call(handle.clone(), move |host, _| host.service(&checked)).await?;
    if !matches!(client.view()?.phase.as_str(), "idle" | "stopped") {
        return Err(failure("MODEL_SERVICE_BUSY"));
    }
    let settings = client.selected()?;
    let cache = ModelCache::new(&settings.cache, 2 * 1024 * 1024 * 1024).map_err(cache_error)?;
    super::resources::admit(&settings.cache, settings.bundle.model_bytes)?;
    if settings.bundle.import_only() {
        return Err(failure("MODEL_IMPORT_REQUIRED"));
    }
    let spec = settings.bundle.spec()?;
    if *cancelled.borrow() {
        return Err(failure("MODEL_DOWNLOAD_CANCELLED"));
    }
    // No database actor or UI queue is held during transport. The cache independently
    // owns the digest lock, resumable partial and verified atomic publication.
    // ModelCache itself owns bounded retries, range validation and digest verification.
    let result = match cache.ensure_with_cancel(&spec, cancelled.clone()).await {
        Err(error) if origin_unavailable(&error) => {
            let Some(alternate) = settings.bundle.alternate_spec()? else {
                return Err(cache_error(error));
            };
            eprintln!(
                "Reviewed model primary source unavailable; trying the pinned publisher alternate"
            );
            cache.ensure_with_cancel(&alternate, cancelled).await
        }
        result => result,
    };
    match result {
        Ok(_) => {}
        Err(CacheError::Cancelled) => {
            if !settings.check_installed().await? {
                return Err(failure("MODEL_DOWNLOAD_CANCELLED"));
            }
        }
        Err(error) => return Err(cache_error(error)),
    }
    let checked = handle.clone();
    crate::actor::call(handle, move |host, _| {
        let current = host.service(&checked)?;
        if current.selected()?.bundle.model_sha != settings.bundle.model_sha {
            return Err(failure("MODEL_SERVICE_CHANGED"));
        }
        current.installed(true)?;
        current.view()
    })
    .await
}
pub(crate) async fn close_model_import(
    handle: String,
    operation: String,
) -> Result<(), BridgeError> {
    close_model_transfer(handle, operation, false).await
}
pub(crate) async fn close_model_download(
    handle: String,
    operation: String,
) -> Result<(), BridgeError> {
    close_model_transfer(handle, operation, true).await
}
async fn close_model_transfer(
    handle: String,
    operation: String,
    download: bool,
) -> Result<(), BridgeError> {
    crate::actor::close_import_signal(&handle, &operation, download)?;
    crate::actor::call(handle, move |host, _| {
        host.signals
            .lock()
            .map_err(|_| failure("HOST_INTERNAL"))?
            .imports
            .remove(&operation);
        Ok(())
    })
    .await
}
pub(crate) async fn start_model_service(
    handle: String,
    request: String,
) -> Result<ModelServiceView, BridgeError> {
    crate::actor::call(handle.clone(), move |host, rt| {
        rt.block_on(host.start_service(&handle, &request))
    })
    .await
}
pub(crate) async fn stop_model_service(
    handle: String,
    instance: String,
) -> Result<ModelServiceView, BridgeError> {
    crate::actor::stop_model_signal(&handle, &instance)?;
    crate::actor::call(handle.clone(), move |host, rt| {
        rt.block_on(host.stop_service(&handle, &instance))
    })
    .await
}

fn origin_unavailable(error: &CacheError) -> bool {
    matches!(
        error,
        CacheError::Timeout
            | CacheError::Connection
            | CacheError::Transport
            | CacheError::Incomplete
            | CacheError::Http(403 | 404 | 408 | 410 | 429 | 500..=599)
    )
}

#[cfg(test)]
mod origin_failover_tests {
    use super::*;
    #[test]
    fn only_source_unavailability_can_switch_to_the_reviewed_alternate() {
        assert!(origin_unavailable(&CacheError::Http(503)));
        assert!(origin_unavailable(&CacheError::Timeout));
        assert!(!origin_unavailable(&CacheError::Integrity));
        assert!(!origin_unavailable(&CacheError::Protocol));
        assert!(!origin_unavailable(&CacheError::Redirect));
        assert!(!origin_unavailable(&CacheError::Http(401)));
    }
}

/// Unlike the explicit stop command this operation cannot cancel a run. The
/// actor rechecks activity against the live instance, ignoring cached UI state.
pub(crate) async fn release_idle_model(
    handle: String,
    instance: String,
    automatic: bool,
) -> Result<bool, BridgeError> {
    crate::actor::call(handle.clone(),move|registry,rt|{
        let service=registry.service(&handle)?;
        let view=service.view()?;
        if view.phase!="ready" || view.instance_id.as_deref()!=Some(instance.as_str()){
            return Ok(false)
        }
        let ids={
            let controls=registry.signals.lock().map_err(|_|failure("HOST_INTERNAL"))?;
            if controls.model_reserved(){return Ok(false)}
            controls.runs.keys().cloned().collect::<Vec<_>>()
        };
        let h=registry.current(&handle)?;
        let Some(model)=h.model.as_ref() else{return Ok(false)};
        if !idle_enough(automatic,h.model_idle.lock().map_err(|_|failure("HOST_INTERNAL"))?.elapsed(),
          std::sync::Arc::strong_count(&model.gateway)) {return Ok(false)}
        for id in ids {
            let run=h.journal.agent_view(LOCAL_OWNER,&id).map_err(|_|failure("RUN_STORAGE_UNAVAILABLE"))?;
            use orange_agent_runtime::engine::Phase;
            if matches!(run.phase,Phase::Ready|Phase::ModelPending|Phase::ToolsPending|Phase::AwaitingUser){return Ok(false)}
        }
        if collaboration::expects_local_model(&h.root)?{return Ok(false)}
        let db=studio::db(&h.root)?;
        let pending:bool=db.query_row("SELECT EXISTS(SELECT 1 FROM studio_jobs_v1 WHERE lane='local' AND phase IN ('queued','running','stopping','unknown'))",[],|r|r.get(0))
            .map_err(|_|failure("STUDIO_STORAGE"))?;
        if pending{return Ok(false)}
        drop(db);
        let stopped=rt.block_on(service.stop(&instance))?;
        if !matches!(stopped.phase.as_str(),"stopped"|"idle"){return Ok(false)}
        h.model=None;
        h.txt=None;
        Ok(true)
    }).await
}

fn idle_enough(automatic: bool, elapsed: std::time::Duration, connections: usize) -> bool {
    connections == 1 && (!automatic || elapsed >= std::time::Duration::from_secs(300))
}

#[cfg(test)]
mod idle_tests {
    use super::*;
    #[test]
    fn explicit_release_cannot_interrupt_an_in_flight_clone() {
        use std::time::Duration;
        assert!(!idle_enough(true, Duration::from_secs(299), 1));
        assert!(idle_enough(true, Duration::from_secs(300), 1));
        assert!(idle_enough(false, Duration::ZERO, 1));
        assert!(!idle_enough(false, Duration::from_secs(500), 2));
        let mut signals = crate::actor::Signals::default();
        assert!(!signals.model_reserved());
        signals.chat = Some(("ticket".into(), tokio::sync::watch::channel(false).0));
        assert!(signals.model_reserved());
    }
}
