use orange_control_plane::api_startup::ApiSettings;
use orange_control_plane::payments::vouchers;
use orange_control_plane::telemetry::{self, ApiRole};
use orange_control_plane::{
    auth::{
        routes,
        users::{UserIdentity, UserOidcConfig},
    },
    store::Store,
};
use std::{env, error::Error, net::SocketAddr};
#[cfg(unix)]
type Loader<T> = fn(&std::path::Path) -> Result<T, &'static str>;
#[cfg(unix)]
pub(crate) struct ConnectorLoaders {
    pub repositories: Loader<orange_control_plane::repo_connector::registry::Sources>,
    pub notion: Loader<orange_control_plane::notion::registry::Sources>,
    pub confluence: Loader<orange_control_plane::confluence::registry::Sources>,
}
#[cfg(unix)]
impl Default for ConnectorLoaders {
    fn default() -> Self {
        Self {
            repositories: orange_control_plane::repo_connector::registry::Sources::load_private,
            notion: orange_control_plane::notion::registry::Sources::load_private,
            confluence: orange_control_plane::confluence::registry::Sources::load_private,
        }
    }
}

pub(crate) async fn run(#[cfg(unix)] loaders: ConnectorLoaders) -> Result<(), Box<dyn Error>> {
    if env::args_os().nth(1).as_deref() == Some(std::ffi::OsStr::new("--usd-sandbox")) {
        if env::var("ORANGE_ENV").as_deref() != Ok("development") {
            return Err("USD sandbox requires development".into());
        }
        let store = Store::connect_development(&env::var("DATABASE_URL")?).await?;
        let args: Vec<_> = env::args().skip(2).collect();
        #[cfg(unix)]
        if let [cmd, offer] = args.as_slice()
            && cmd == "check-stripe"
        {
            let path = env::var_os("ORANGE_STRIPE_TEST_CONFIG")
                .ok_or("Stripe test configuration required")?;
            let provider =
                orange_control_plane::payments::Sandbox::load(std::path::Path::new(&path))?;
            println!("{}", provider.check_usd_offer(store.pool(), offer).await?);
            return Ok(());
        }
        if args == ["init"] || args == ["init-independent"] {
            let empty: bool = sqlx::query_scalar(
                "SELECT NOT EXISTS (SELECT FROM pg_catalog.pg_tables WHERE schemaname='public')",
            )
            .fetch_one(store.pool())
            .await?;
            if !empty {
                return Err("use a new database for the USD sandbox".into());
            }
            store.migrate().await?;
        }
        let receipt = vouchers::operator(&store, &args).await?;
        println!("{receipt}");
        return Ok(());
    }
    if env::args_os()
        .skip(1)
        .eq([std::ffi::OsString::from("--migrate-development")])
    {
        if env::var("ORANGE_ENV").as_deref() != Ok("development") {
            return Err("development migration requires explicit environment".into());
        }
        let store = Store::connect_offline_migration(&env::var("DATABASE_URL")?).await?;
        store.migrate().await?;
        println!("Development database migrations verified");
        return Ok(());
    }
    if env::args_os()
        .skip(1)
        .eq([std::ffi::OsString::from("--migrate-private-restore")])
    {
        // Offline mode is usable only in a new, private recovery database. It starts
        // no listener, provider, scheduler, payment adapter, Worker or maintenance loop.
        let database_url =
            env::var("DATABASE_URL").map_err(|_| "Private restore database required")?;
        let url =
            reqwest::Url::parse(&database_url).map_err(|_| "Invalid private restore database")?;
        let database = url
            .path()
            .strip_prefix('/')
            .ok_or("Private database name required")?;
        let suffix = database
            .strip_prefix("orange_recovered_")
            .ok_or("Recovery database required")?;
        if !matches!(url.scheme(), "postgres" | "postgresql")
            || !matches!(url.host_str(), Some("localhost" | "127.0.0.1" | "[::1]"))
            || url.query().is_some()
            || url.fragment().is_some()
            || suffix.len() != 32
            || !suffix
                .bytes()
                .all(|v| v.is_ascii_digit() || (b'a'..=b'f').contains(&v))
        {
            return Err("Dedicated loopback recovery database required".into());
        }
        let store = Store::connect_offline_migration(&database_url).await?;
        let private:bool=sqlx::query_scalar("SELECT datname=$1 AND pg_get_userbyid(datdba)=current_user AND NOT EXISTS(
            SELECT FROM aclexplode(coalesce(datacl,acldefault('d',datdba))) g WHERE g.grantee<>datdba AND g.privilege_type='CONNECT')
            FROM pg_database WHERE datname=current_database()")
            .bind(database).fetch_one(store.pool()).await?;
        if !private {
            return Err(
                "Restore database must be private and owned by the migration account".into(),
            );
        }
        store.migrate().await?;
        println!("Migrated private restore database offline");
        return Ok(());
    }
    #[cfg(unix)]
    if env::args_os()
        .skip(1)
        .eq([std::ffi::OsString::from("--audit-personal-s3")])
    {
        // No listener, schema migration, provider write, or queue processing.
        if env::var("ORANGE_ENV").as_deref() != Ok("development") {
            return Err("Only isolated personal trials may be audited".into());
        }
        let dsn = env::var("DATABASE_URL")?;
        let url = reqwest::Url::parse(&dsn).map_err(|_| "Private database required")?;
        let name = url
            .path()
            .strip_prefix("/orange_trial_")
            .ok_or("Trial database required")?;
        if !matches!(url.scheme(), "postgres" | "postgresql")
            || !matches!(url.host_str(), Some("127.0.0.1" | "[::1]"))
            || url.query().is_some()
            || url.fragment().is_some()
            || !(1..=48).contains(&name.len())
            || !name
                .bytes()
                .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'_')
        {
            return Err("Private trial database required".into());
        }
        let path =
            env::var_os("ORANGE_ARTIFACT_S3_CONFIG").ok_or("Missing personal S3 registration")?;
        let store = Store::connect_offline_migration(&dsn).await?;
        let (root, verified) = orange_control_plane::artifacts::ArtifactStore::audit_personal_s3(
            store.pool().clone(),
            std::path::Path::new(&path),
        )
        .await?;
        println!("{}", serde_json::json!({"root":root,"verified":verified}));
        return Ok(());
    }
    let settings = ApiSettings::load(ApiRole::User)?;
    let config: UserOidcConfig = settings.identity()?;
    settings.validate_oidc(
        &config.environment,
        &config.client_id,
        &config.client_secret,
    )?;
    if settings.describe() {
        return Ok(());
    }
    // Opening an unfenced trial must fail before any model launch or DDL.
    // Recheck in prepare_listener_schema immediately before migration.
    let store = Store::connect_development(&settings.database_url).await?;
    let meter = if let Some(path) = env::var_os("ORANGE_METER_CONFIG") {
        Some(orange_control_plane::meter_bootstrap::load(std::path::Path::new(&path)).await?)
    } else {
        None
    };
    let result = serve(
        store,
        meter.clone(),
        settings,
        config,
        #[cfg(unix)]
        loaders,
    )
    .await;
    if let Some(meter) = meter {
        meter.shutdown().await?;
    }
    result
}
async fn serve(
    store: Store,
    meter: Option<orange_model_runtime::meter_service::TrustedMeter>,
    settings: ApiSettings,
    config: UserOidcConfig,
    #[cfg(unix)] loaders: ConnectorLoaders,
) -> Result<(), Box<dyn Error>> {
    if meter.is_some()
        && env::var_os("ORANGE_ARTIFACT_ROOT").is_none()
        && env::var_os("ORANGE_ARTIFACT_S3_CONFIG").is_none()
    {
        return Err("trusted pricing requires the private artifact writer".into());
    }
    let address = settings.bind;
    store.prepare_listener_schema().await?;
    let identity = UserIdentity::discover(store.pool().clone(), config).await?;
    #[cfg(unix)]
    let identity = if let Some(path) = env::var_os("ORANGE_PG_VIEW_SOURCES") {
        let mut identity = identity;
        identity.pg_sources =
            orange_control_plane::pg_view_sources::Sources::load_development_file(
                std::path::Path::new(&path),
            )?;
        identity
    } else {
        identity
    };
    #[cfg(unix)]
    let identity = if let Some(path) = env::var_os("ORANGE_S3_SOURCES") {
        let mut identity = identity;
        identity.s3_sources = orange_control_plane::s3_sources::Sources::load_development_file(
            std::path::Path::new(&path),
        )?;
        identity
    } else {
        identity
    };
    #[cfg(unix)]
    let identity = if let Some(path) = env::var_os("ORANGE_REPOSITORY_SOURCES") {
        let mut identity = identity;
        identity.repository_sources = (loaders.repositories)(std::path::Path::new(&path))?;
        identity
    } else {
        identity
    };
    #[cfg(unix)]
    let identity = if let Some(path) = env::var_os("ORANGE_NOTION_SOURCES") {
        let mut identity = identity;
        identity.notion_sources = (loaders.notion)(std::path::Path::new(&path))?;
        identity
    } else {
        identity
    };
    #[cfg(unix)]
    let identity = if let Some(path) = env::var_os("ORANGE_CONFLUENCE_SOURCES") {
        let mut identity = identity;
        identity.confluence_sources = (loaders.confluence)(std::path::Path::new(&path))?;
        identity
    } else {
        identity
    };
    let root = env::var_os("ORANGE_ARTIFACT_ROOT");
    let remote = env::var_os("ORANGE_ARTIFACT_S3_CONFIG");
    let artifacts = if root.is_some() || remote.is_some() {
        let bytes = env::var("ORANGE_ARTIFACT_BYTE_LIMIT")
            .unwrap_or_else(|_| "1073741824".into())
            .parse()?;
        let records = env::var("ORANGE_ARTIFACT_RECORD_LIMIT")
            .unwrap_or_else(|_| "10000".into())
            .parse()?;
        use orange_control_plane::artifacts::ArtifactStore;
        Some(match (root, remote) {
            (Some(root), None) => {
                ArtifactStore::open_local_with_meter(
                    store.pool().clone(),
                    std::path::Path::new(&root),
                    bytes,
                    records,
                    meter,
                )
                .await?
            }
            (None, Some(config)) => {
                ArtifactStore::open_versioned_with_meter(
                    store.pool().clone(),
                    std::path::Path::new(&config),
                    bytes,
                    records,
                    meter,
                )
                .await?
            }
            _ => return Err("Choose a single artifact backend".into()),
        })
    } else {
        None
    };
    #[cfg(unix)]
    let payments = env::var_os("ORANGE_STRIPE_TEST_CONFIG")
        .map(|path| {
            orange_control_plane::payments::Sandbox::load(std::path::Path::new(&path)).map(
                |provider| {
                    orange_control_plane::payments::Payments::new(identity.clone(), provider)
                },
            )
        })
        .transpose()?;
    let market = vouchers::market(store.pool()).await?;
    let mut app = routes::router(identity.clone()).merge(routes::confluence_router(
        identity.clone(),
        artifacts.clone(),
    ));
    #[cfg(unix)]
    let audio = env::var_os("ORANGE_AUDIO_METER_CONFIG")
        .map(|path| {
            orange_control_plane::artifacts::AudioMeter::from_file(std::path::Path::new(&path))
        })
        .transpose()?;
    if env::var_os("ORANGE_AUDIO_METER_CONFIG").is_some() && artifacts.is_none() {
        return Err("Audio measurement requires the private artifact writer".into());
    }
    #[cfg(not(unix))]
    if env::var_os("ORANGE_AUDIO_METER_CONFIG").is_some() {
        return Err("No qualified audio decoder for this target".into());
    }
    #[cfg(unix)]
    if let Some(p) = &payments {
        app = app.merge(p.router());
    }
    if market.is_some() {
        if identity.config.environment != "dev" {
            return Err("USD sandbox requires development".into());
        }
        app = app.merge(vouchers::router(
            identity.clone(),
            env::var_os("ORANGE_STRIPE_TEST_CONFIG").is_none(),
        ));
    }
    if let Some(objects) = &artifacts {
        app = app.merge(orange_control_plane::artifacts::http::build_router(
            identity,
            objects.clone(),
            #[cfg(unix)]
            audio,
        ));
    }
    let app = app.merge(orange_control_plane::health::router(store.pool().clone()));
    let edge = orange_control_plane::http_edge::HttpEdge::new(settings.http_edge);
    let app = app.layer(axum::middleware::from_fn(move |req, next| {
        vouchers::check_unit(market, req, next)
    }));
    let app = edge.protect(app);
    let (app, metrics) =
        telemetry::configure_listener(app, ApiRole::User, settings.metrics_bind).await?;
    let app =
        orange_control_plane::diagnostics::observe(app, ApiRole::User, settings.diagnostic_log);
    let api_listener = tokio::net::TcpListener::bind(address).await?;
    let (stop, mut stopped) = tokio::sync::watch::channel(false);
    let index_stop = stop.subscribe();
    let index_sync = if let Some(path) = env::var_os("ORANGE_PERSONAL_INDEXES") {
        if env::var("ORANGE_ENV").as_deref() != Ok("development") {
            return Err("Regional indexes require isolated development databases".into());
        }
        let store = artifacts
            .clone()
            .ok_or("Regional indexes require the artifact writer")?;
        store.configure_regional_indexes(std::path::Path::new(&path), metrics.as_ref())?;
        Some(tokio::spawn(async move {
            store.maintain_regional_indexes(index_stop).await;
        }))
    } else {
        None
    };
    let mut http_stopped = stop.subscribe();
    let gateway_task = if let Some(path) = env::var_os("ORANGE_WORKER_GATEWAY_CONFIG") {
        let objects = artifacts
            .clone()
            .ok_or("Co-hosted output Gateway requires the existing artifact writer")?;
        let address: SocketAddr = env::var("ORANGE_WORKER_GATEWAY_BIND")
            .unwrap_or_else(|_| "127.0.0.1:43104".into())
            .parse()?;
        if !address.ip().is_loopback() {
            return Err("Development output Gateway must remain loopback".into());
        }
        let (id, tls) = orange_control_plane::worker::bootstrap::load(std::path::Path::new(&path))?;
        let sessions =
            orange_control_plane::worker::WorkerSessionStore::new(store.pool().clone(), id)?;
        let gateway_listener = tokio::net::TcpListener::bind(address).await?;
        eprintln!(
            "Development output Gateway listening on {}",
            gateway_listener.local_addr()?
        );
        let mut gateway_stopped = stop.subscribe();
        let gateway_stop = stop.clone();
        Some(tokio::spawn(async move {
            let result = orange_control_plane::worker::gateway::serve_with_output_store(
                gateway_listener,
                tls,
                sessions,
                objects,
                async move {
                    let _ = gateway_stopped.changed().await;
                },
            )
            .await;
            let _ = gateway_stop.send(true);
            result
        }))
    } else {
        None
    };
    let mut model_stop = stop.subscribe();
    let model_store = store.clone();
    let cloud_results = tokio::spawn(async move {
        let mut tick = tokio::time::interval(std::time::Duration::from_secs(2));
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        loop {
            tokio::select! {_=model_stop.changed()=>break,_=tick.tick()=>{
                let result=tokio::select!{_=model_stop.changed()=>break,result=routes::reconcile_cloud_models(model_store.pool())=>result};
                if result.is_err(){eprintln!("Cloud model reconciliation deferred");}
                let retirement=tokio::select!{_=model_stop.changed()=>break,result=model_store.maintain_budget_closures(32)=>result};
                if !matches!(retirement,Ok((_,0))){eprintln!("Budget job stops remain pending");}
            }}
        }
    });
    let earning_store = store.clone();
    let mut earning_stop = stop.subscribe();
    let earning_reviews = tokio::spawn(async move {
        let mut tick = tokio::time::interval(std::time::Duration::from_secs(30));
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        loop {
            tokio::select! {_=earning_stop.changed()=>break,_=tick.tick()=>{
                let result=tokio::select!{_=earning_stop.changed()=>break,result=orange_control_plane::provider_earnings::prepare_reviews(earning_store.pool(),100)=>result};
                if result.is_err(){eprintln!("Mature development earnings remain pending review");}
            }}
        }
    });
    let mut expiry_stopped = stop.subscribe();
    let expiry_store = store.clone();
    let queue_expiry = tokio::spawn(async move {
        let mut tick = tokio::time::interval(std::time::Duration::from_secs(60));
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        let mut cursor = orange_control_plane::store::QueueExpiryCursor::default();
        loop {
            tokio::select! {
                _=expiry_stopped.changed()=>break,
                _=tick.tick()=>{
                    let cloud=tokio::select!{
                        _=expiry_stopped.changed()=>break,
                        result=routes::expire_cloud_workspaces(expiry_store.pool())=>result,
                    };
                    if cloud.is_err(){eprintln!("Cloud workspace expiry deferred");}
                    let activation = tokio::select! {
                        _ = expiry_stopped.changed() => break,
                        result = orange_control_plane::admin::activate_due_text_prices(expiry_store.pool()) => result,
                    };
                    if activation.is_err() { eprintln!("Scheduled development price activation deferred"); }
                    let isolation=tokio::select!{
                        _=expiry_stopped.changed()=>break,
                        result=orange_control_plane::worker::isolation_observations::expire(expiry_store.pool())=>result
                    };
                    if isolation.is_err() {eprintln!("Isolation observation retention deferred");}
                    let enrollments=tokio::select! {
                        _=expiry_stopped.changed()=>break,
                        result=orange_control_plane::auth::routes::prune_worker_enrollment_grants(expiry_store.pool())=>result
                    };
                    if enrollments.is_err() {eprintln!("Worker enrollment retention deferred");}
                    let pruned=tokio::select!{
                        _=expiry_stopped.changed()=>break,
                        result=orange_control_plane::events::prune_old_notifications(expiry_store.pool(),8,128)=>result
                    };
                    if !matches!(pruned,Ok((_,0))) { eprintln!("Operational event retention requires review"); }
                    let result=tokio::select!{_=expiry_stopped.changed()=>break,result=expiry_store.maintain_queued_ready(&mut cursor,100)=>result};
                    if !matches!(result,Ok((_,0))){eprintln!("Queue expiration remains unresolved; no execution cleanup is inferred");}
                }
            }
        }
    });
    let maintenance=artifacts.clone().map(|objects| tokio::spawn(async move {
        let mut tick=tokio::time::interval(std::time::Duration::from_secs(60));
        loop {tokio::select! {
            _=stopped.changed()=>break,
            _=tick.tick()=>{
                let result=tokio::select! {_=stopped.changed()=>break,result=objects.collect(100)=>result};
                if result.is_err(){eprintln!("Artifact maintenance unavailable; unresolved objects remain accounted for");}
                let settlement=tokio::select! {_=stopped.changed()=>break,result=objects.settle_ready(100)=>result};
                if !matches!(settlement,Ok((_,0))){eprintln!("Unresolved development settlements remain pending");}
            }
        }}
    }));
    eprintln!(
        "Development User API listening on {}; shared output Gateway and test merchant are opt-in",
        api_listener.local_addr()?
    );
    let signal_stop = stop.clone();
    #[cfg(unix)]
    let statements = payments.clone().map(|p|{
        let mut shutdown=stop.subscribe();
        tokio::spawn(async move{
            let mut tick=tokio::time::interval(std::time::Duration::from_secs(5));
            tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
            loop{tokio::select!{_=shutdown.changed()=>break,_=tick.tick()=>{
                if p.scan_statement_page().await.is_err(){eprintln!("Sandbox merchant statement pending reconciliation");}
            }}}
        })
    });
    #[cfg(unix)]
    let payment_work=payments.map(|p|{
        let mut shutdown=stop.subscribe();
        tokio::spawn(async move{let mut tick=tokio::time::interval(std::time::Duration::from_secs(3));tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
            loop{tokio::select!{_=shutdown.changed()=>break,_=tick.tick()=>{
                for _ in 0..8{if *shutdown.borrow(){return;}match p.process_one().await{Ok(true)=>{},Ok(false)=>break,Err(_)=>{eprintln!("Sandbox payment work remains pending reconciliation");break;}}}
                if !*shutdown.borrow() && p.process_refund().await.is_err(){eprintln!("Sandbox refund remains pending reconciliation");}
                if !*shutdown.borrow() && p.process_dispute().await.is_err(){eprintln!("Sandbox dispute remains pending reconciliation");}
            }}}
        })
    });
    let signal = tokio::spawn(async move {
        let _ = tokio::signal::ctrl_c().await;
        let _ = signal_stop.send(true);
    });
    let serving = edge
        .serve(api_listener, app, async move {
            let _ = http_stopped.changed().await;
        })
        .await;
    let _ = stop.send(true);
    let gateway_result = if let Some(task) = gateway_task {
        Some(task.await)
    } else {
        None
    };
    if let Some(task) = index_sync {
        task.await?;
    }
    earning_reviews.await?;
    queue_expiry.await?;
    cloud_results.await?;
    #[cfg(unix)]
    if let Some(task) = statements {
        task.await?;
    }
    #[cfg(unix)]
    if let Some(task) = payment_work {
        task.await?;
    }
    if let Some(task) = maintenance {
        task.await?;
    }
    if let Some(objects) = artifacts {
        objects.drain().await?;
    }
    signal.abort();
    serving?;
    if let Some(result) = gateway_result {
        result??;
    }
    Ok(())
}
