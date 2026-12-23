//! Local browser qualification launcher. Only the fixture binary supplies loopback readers.
#[path = "../src/bin/user_api/service.rs"]
mod service;

#[cfg(unix)]
mod fixture {
    use orange_control_plane::{confluence, notion};
    use serde::Deserialize;
    use std::{net::SocketAddr, path::Path, sync::Arc};
    #[derive(Deserialize)]
    #[serde(deny_unknown_fields)]
    struct Config {
        owner_id: String,
        provider: String,
        address: SocketAddr,
        media: SocketAddr,
    }

    fn config(path: &Path, expected: &str) -> Result<Config, &'static str> {
        let c: Config =
            serde_json::from_slice(&std::fs::read(path).map_err(|_| "Missing document fixture")?)
                .map_err(|_| "Invalid document fixture")?;
        if c.provider != expected
            || !c.address.ip().is_loopback()
            || !c.media.ip().is_loopback()
            || c.media == c.address
        {
            return Err("Private distinct loopback endpoints required");
        }
        Ok(c)
    }
    pub fn notion(path: &Path) -> Result<notion::registry::Sources, &'static str> {
        let c = config(path, "notion")?;
        let registration = notion::Registration {
            roots: [(
                "notes".into(),
                notion::Root::Page {
                    page_id: "10000000-0000-4000-8000-000000000001".into(),
                },
            )]
            .into(),
        };
        let reader = registration
            .open_loopback_fixture(c.address, "local-read-token")
            .map_err(|_| "Invalid Notion reader")?;
        let digest = orange_protocol::request_digest(
            "notion.hosted.fixture.v1",
            &(&c.owner_id, &registration),
        )
        .map_err(|_| "Fixture digest")?;
        let mut sources = notion::registry::Sources::default();
        sources.0.insert(
            "notion".into(),
            Arc::new(notion::registry::Registered {
                owner: c.owner_id,
                digest,
                registration,
                reader,
            }),
        );
        Ok(sources)
    }
    pub fn confluence(path: &Path) -> Result<confluence::registry::Sources, &'static str> {
        let c = config(path, "confluence")?;
        let registration = confluence::Registration {
            tenant: "fixture.atlassian.net".into(),
            cloud_id: confluence::fixtures::CLOUD.into(),
            spaces: [(
                "ops".into(),
                confluence::Space {
                    id: "7".into(),
                    key: "OPS".into(),
                },
            )]
            .into(),
            media_hosts: Default::default(),
        };
        let reader = registration
            .open_loopback_fixture(
                c.address,
                c.media,
                &confluence::Credential::CloudOauth {
                    token: "local-read-token".into(),
                },
            )
            .map_err(|_| "Invalid Confluence reader")?;
        let digest = orange_protocol::request_digest(
            "confluence.hosted.fixture.v1",
            &(&c.owner_id, &registration),
        )
        .map_err(|_| "Fixture digest")?;
        let mut sources = confluence::registry::Sources::default();
        sources.0.insert(
            "confluence".into(),
            Arc::new(confluence::registry::Registered {
                owner: c.owner_id,
                digest,
                registration,
                reader,
            }),
        );
        Ok(sources)
    }
}

#[tokio::main]
async fn main() -> std::process::ExitCode {
    orange_control_plane::api_startup::exit(
        service::run(
            #[cfg(unix)]
            service::ConnectorLoaders {
                notion: fixture::notion,
                confluence: fixture::confluence,
                ..Default::default()
            },
        )
        .await,
    )
}
