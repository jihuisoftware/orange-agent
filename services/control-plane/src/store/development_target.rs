//! Keep the development control plane outside the regional staging and production namespaces.
use super::Store;
use crate::api_startup::StartupError;
use serde::Deserialize;
use sqlx::postgres::PgConnectOptions;
use std::{
    collections::HashSet,
    error::Error,
    sync::{Arc, LazyLock},
};
use tokio::sync::Notify;

#[derive(Deserialize)]
struct Names {
    database: String,
    database_role: String,
}
#[derive(Deserialize)]
struct Stages {
    staging: Names,
    production: Names,
}
#[derive(Deserialize)]
struct Regions {
    regions: Vec<String>,
}

struct Reserved {
    databases: HashSet<String>,
    roles: HashSet<String>,
}

static RESERVED: LazyLock<Reserved> = LazyLock::new(|| {
    let stages: Stages =
        serde_json::from_str(include_str!("../../../../server/config/environment-names.json"))
            .expect("valid fixed environment template");
    let regions: Regions =
        serde_json::from_str(include_str!("../../../../server/config/service-regions.json"))
            .expect("valid fixed regional inventory");
    let mut names = Reserved {
        databases: HashSet::new(),
        roles: HashSet::new(),
    };
    for stage in [stages.staging, stages.production] {
        for region in &regions.regions {
            names
                .databases
                .insert(stage.database.replace("{region}", region));
            names
                .roles
                .insert(stage.database_role.replace("{region}", region));
        }
    }
    names
});

fn forbidden(source: &'static str) -> StartupError {
    StartupError {
        code: "CONFIG_DATABASE_ENVIRONMENT_FORBIDDEN",
        field: "database",
        source,
    }
}

pub(crate) fn options(url: &str, source: &'static str) -> Result<PgConnectOptions, StartupError> {
    let invalid = || StartupError {
        code: "CONFIG_VALUE_INVALID",
        field: "database",
        source,
    };
    if !url.starts_with("postgresql:") && !url.starts_with("postgres:") {
        return Err(invalid());
    }
    let opts = url.parse::<PgConnectOptions>().map_err(|_| invalid())?;
    let user = opts.get_username();
    if RESERVED.roles.contains(user)
        || RESERVED
            .databases
            .contains(opts.get_database().unwrap_or(user))
    {
        return Err(forbidden(source));
    }
    Ok(opts)
}

impl Store {
    /// Validate the parsed destination before connecting and the server-reported identity
    /// on every new physical connection, before it can serve migrations or application SQL.
    pub async fn connect_development(url: &str) -> Result<Self, Box<dyn Error>> {
        Self::development_pool(url, true).await
    }

    /// Only the offline migration CLI may open a logically fenced database.
    /// prepare_listener_schema independently enforces the live writer gate.
    pub async fn connect_offline_migration(url: &str) -> Result<Self, Box<dyn Error>> {
        Self::development_pool(url, false).await
    }

    async fn development_pool(url: &str, online: bool) -> Result<Self, Box<dyn Error>> {
        use sqlx::Connection;
        let options = options(url, "configuration")?;
        let rejected = Arc::new(Notify::new());
        let startup = rejected.clone();
        let fenced = Arc::new(Notify::new());
        let refusal = fenced.clone();
        let pool=Self::pool_options().after_connect(move |connection,_| {
            let rejected=rejected.clone();
            let fenced=fenced.clone();
            Box::pin(async move {
                let (db,login,role): (String,String,String)=sqlx::query_as(
                    "SELECT pg_catalog.current_database()::text, SESSION_USER::text, CURRENT_USER::text"
                ).fetch_one(&mut *connection).await?;
                if RESERVED.databases.contains(&db) || RESERVED.roles.contains(&login) || RESERVED.roles.contains(&role) {
                    rejected.notify_one();
                    return Err(sqlx::Error::Protocol("development database namespace refused".into()));
                }
                if online {
                    let mut tx=connection.begin().await?;
                    if !Self::writer_allowed(&mut tx,true).await? {
                        fenced.notify_one();
                        return Err(sqlx::Error::Protocol("personal writer fenced".into()));
                    }
                    tx.commit().await?;
                }
                Ok(())
            })
        }).connect_lazy_with(options);
        tokio::select! {
            biased;
            _=refusal.notified()=>return Err(Self::writer_error().into()),
            _=startup.notified()=>return Err(forbidden("server").into()),
            result=pool.acquire()=>drop(result.map_err(super::StoreError::from)?),
        };
        Ok(Self { pool })
    }
}
