//! Read the personal wallet, budget pages, and closure status with a scoped automation key.
mod codec;
mod wire;
pub use wire::{
    BudgetClosureStatus, BudgetView, PersonalBudgetClosureView, PersonalBudgetList, ProviderIncome,
    ProviderIncomeList, WalletView,
};

use reqwest::{
    Client, Url,
    header::{ACCEPT, AUTHORIZATION, CONTENT_TYPE, HeaderValue},
    redirect::Policy,
};
use serde::de::DeserializeOwned;
use std::time::Duration;
use thiserror::Error;

#[derive(Debug, Error)]
pub enum Error {
    #[error("invalid account SDK configuration or parameter")]
    InvalidInput,
    #[error("account response did not match its contract")]
    InvalidResponse,
    #[error("account request failed at the transport")]
    Transport,
    #[error("Orange Agent HTTP {status} ({code})")]
    Api {
        status: u16,
        code: String,
        request_id: String,
    },
}
pub struct AccountClient {
    origin: Url,
    authorization: HeaderValue,
    earnings_key: bool,
    require_version: bool,
    http: Client,
}
const PREFIX: &str = "/api/v1/automation/account/";
const MAX_RESPONSE: usize = 1024 * 1024;

impl AccountClient {
    pub fn new(origin: &str, token: &str) -> Result<Self, Error> {
        if !codec::valid_token(token) || origin.bytes().any(|c| c <= 32 || b"\\?#@".contains(&c)) {
            return Err(Error::InvalidInput);
        }
        let authority = origin
            .strip_prefix("https://")
            .or_else(|| origin.strip_prefix("http://"))
            .ok_or(Error::InvalidInput)?;
        if authority
            .strip_suffix('/')
            .unwrap_or(authority)
            .contains('/')
        {
            return Err(Error::InvalidInput);
        }
        let origin = Url::parse(origin).map_err(|_| Error::InvalidInput)?;
        if origin.host_str().is_none()
            || (origin.scheme() == "http"
                && !matches!(origin.host_str(), Some("127.0.0.1" | "[::1]")))
        {
            return Err(Error::InvalidInput);
        }
        let mut authorization =
            HeaderValue::from_str(&format!("Bearer {token}")).map_err(|_| Error::InvalidInput)?;
        authorization.set_sensitive(true);
        let http = Client::builder()
            .no_proxy()
            .redirect(Policy::none())
            .timeout(Duration::from_secs(15))
            .build()
            .map_err(|_| Error::Transport)?;
        Ok(Self {
            origin,
            authorization,
            earnings_key: token.starts_with("oe1."),
            require_version: false,
            http,
        })
    }
    /// Require the service to acknowledge v1. By default an older service may omit the version.
    pub fn require_version(mut self) -> Self {
        self.require_version = true;
        self
    }

    fn endpoint(&self, path: &str) -> Url {
        let mut url = self.origin.clone();
        url.set_path(&format!("{PREFIX}{path}"));
        url
    }
    async fn get<T: DeserializeOwned>(&self, url: Url) -> Result<T, Error> {
        if self.earnings_key != (url.path() == "/api/v1/automation/account/earnings") {
            return Err(Error::InvalidInput);
        }
        let mut response = self
            .http
            .get(url)
            .header(ACCEPT, "application/json")
            .header("orange-account-version", "1")
            .header(AUTHORIZATION, self.authorization.clone())
            .send()
            .await
            .map_err(|_| Error::Transport)?;
        let status = response.status().as_u16();
        if (300..400).contains(&status) {
            return Err(Error::Api {
                status,
                code: "REDIRECT_REFUSED".into(),
                request_id: String::new(),
            });
        }
        if status == 200 {
            let mut values = response.headers().get_all("orange-account-version").iter();
            match (values.next(), values.next()) {
                (Some(v), None) if v.as_bytes() == b"1" => (),
                (None, None) if !self.require_version => (),
                _ => return Err(Error::InvalidResponse),
            }
        }
        let json = response
            .headers()
            .get(CONTENT_TYPE)
            .and_then(|v| v.to_str().ok())
            .and_then(|v| v.split(';').next())
            .is_some_and(|v| v.trim().eq_ignore_ascii_case("application/json"));
        if !json {
            return Err(Error::InvalidResponse);
        }
        let mut bytes = Vec::new();
        while let Some(chunk) = response.chunk().await.map_err(|_| Error::Transport)? {
            if chunk.len() > MAX_RESPONSE - bytes.len() {
                return Err(Error::InvalidResponse);
            }
            bytes.extend_from_slice(&chunk);
        }
        if status == 200 {
            return serde_json::from_slice(&bytes).map_err(|_| Error::InvalidResponse);
        }
        let error: wire::ApiError =
            serde_json::from_slice(&bytes).map_err(|_| Error::InvalidResponse)?;
        let code = if error.code.len() <= 96
            && error
                .code
                .as_bytes()
                .first()
                .is_some_and(u8::is_ascii_uppercase)
            && error
                .code
                .bytes()
                .all(|c| c.is_ascii_uppercase() || c.is_ascii_digit() || c == b'_')
        {
            error.code
        } else {
            "API_ERROR".into()
        };
        Err(Error::Api {
            status,
            code,
            request_id: error.request_id,
        })
    }
    pub async fn wallet(&self) -> Result<WalletView, Error> {
        self.get(self.endpoint("wallet")).await
    }
    fn page_url(&self, resource: &str, after: Option<&str>, limit: u8) -> Result<Url, Error> {
        if !(1..=100).contains(&limit) || after.is_some_and(|s| !codec::valid_id(s)) {
            return Err(Error::InvalidInput);
        }
        let mut url = self.endpoint(resource);
        url.query_pairs_mut()
            .append_pair("limit", &limit.to_string());
        if let Some(cursor) = after {
            url.query_pairs_mut().append_pair("after", cursor);
        }
        Ok(url)
    }
    pub async fn budgets(
        &self,
        after: Option<&str>,
        limit: u8,
    ) -> Result<PersonalBudgetList, Error> {
        let url = self.page_url("budgets", after, limit)?;
        let page: PersonalBudgetList = self.get(url).await?;
        if page.data.len() > usize::from(limit) {
            return Err(Error::InvalidResponse);
        }
        Ok(page)
    }
    /// Read settlements belonging to the supplier account behind an oe1 credential.
    pub async fn earnings(
        &self,
        after: Option<&str>,
        limit: u8,
    ) -> Result<ProviderIncomeList, Error> {
        let page: ProviderIncomeList = self.get(self.page_url("earnings", after, limit)?).await?;
        let mut jobs = std::collections::HashSet::new();
        if page.data.len() > usize::from(limit)
            || page
                .data
                .iter()
                .any(|row| after == Some(row.job_id.as_str()) || !jobs.insert(&row.job_id))
            || page.next_cursor.as_ref().is_some_and(|next| {
                page.data.len() != usize::from(limit)
                    || page.data.last().map(|row| &row.job_id) != Some(next)
            })
        {
            return Err(Error::InvalidResponse);
        }
        Ok(page)
    }
    pub async fn budget_closure(&self, root: &str) -> Result<PersonalBudgetClosureView, Error> {
        if !codec::valid_id(root) || matches!(root, "." | "..") {
            return Err(Error::InvalidInput);
        }
        let view: PersonalBudgetClosureView = self
            .get(self.endpoint(&format!("budgets/{root}/closure")))
            .await?;
        if view.budget.root_budget_id != root {
            return Err(Error::InvalidResponse);
        }
        Ok(view)
    }
}
