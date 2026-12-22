use super::{BridgeError, Host, failure, selected_workspace_grant};
use crate::api::checks::{CheckReport, CheckSelection};
use orange_agent_runtime::workspace::{WorkspaceGrant, WorkspaceRequest, WorkspaceResult};
use orange_protocol::tools::ReadFileArgs;
use sha2::{Digest, Sha256};

mod suite;
type Result<T> = std::result::Result<T, BridgeError>;
fn digest(s: &str) -> String {
    hex::encode(Sha256::digest(s.as_bytes()))
}
fn changed() -> BridgeError {
    failure("CHECK_CHANGED")
}
fn scope(h: &Host, s: &CheckSelection) -> Result<WorkspaceGrant> {
    let a = &s.scope;
    selected_workspace_grant(h, &a.workspace_id, &a.permission_version, &a.session_token)
}
async fn file(grant: &WorkspaceGrant, path: &str) -> Result<String> {
    let req = WorkspaceRequest::ReadFile(ReadFileArgs {
        path: path.into(),
        start_byte: None,
        max_bytes: Some(8192),
        start_line: None,
        end_line: None,
        expected_sha256: None,
    });
    let receipt = grant
        .execute(grant.owner(), grant.environment(), grant.policy(), req)
        .await
        .map_err(|_| failure("CHECK_READ"))?;
    let WorkspaceResult::ReadFile(f) = receipt.result() else {
        return Err(changed());
    };
    if grant.is_revoked() || f.path != path || digest(&f.content) != f.sha256 {
        return Err(changed());
    }
    if f.truncated
        || f.content.len() > 8192
        || f.content.contains('\0')
        || f.content.trim().is_empty()
    {
        return Err(failure("CHECK_SIZE"));
    }
    Ok(f.content.clone())
}
struct Inputs {
    js: bool,
    source: String,
    cases: String,
    examples: Vec<suite::Example>,
}
impl Inputs {
    async fn read(grant: &WorkspaceGrant, s: &CheckSelection) -> Result<Self> {
        let js = s.source.ends_with(".js");
        if !(js || s.source.ends_with(".sql"))
            || !s.cases.ends_with(".json")
            || [&s.source, &s.cases]
                .iter()
                .any(|p| p.len() > 512 || p.chars().any(char::is_control))
        {
            return Err(failure("CHECK_PATH"));
        }
        let source = file(grant, &s.source).await?;
        let cases = file(grant, &s.cases).await?;
        let examples = suite::parse(&cases).ok_or_else(|| failure("CHECK_CASES"))?;
        Ok(Self {
            js,
            source,
            cases,
            examples,
        })
    }
    fn report(&self, source: &str) -> CheckReport {
        CheckReport {
            source_sha256: digest(source),
            cases_sha256: digest(&self.cases),
            results: suite::execute(self.js, source, &self.examples),
        }
    }
    async fn recheck(&self, grant: &WorkspaceGrant, s: &CheckSelection) -> Result<()> {
        if file(grant, &s.source).await? != self.source
            || file(grant, &s.cases).await? != self.cases
            || grant.is_revoked()
        {
            return Err(changed());
        }
        Ok(())
    }
}
pub(crate) async fn check(handle: String, s: CheckSelection) -> Result<CheckReport> {
    crate::actor::call(handle.clone(), move |registry, rt| {
        let grant = scope(registry.current(&handle)?, &s)?;
        rt.block_on(async {
            let files = Inputs::read(&grant, &s).await?;
            let report = files.report(&files.source);
            files.recheck(&grant, &s).await?;
            Ok(report)
        })
    })
    .await
}
pub(super) const PREFIX: &str = "checked-fix-";
#[cfg(target_vendor = "apple")]
mod repair;
#[cfg(target_vendor = "apple")]
pub(super) use repair::Pending;
#[cfg(target_vendor = "apple")]
pub(crate) use repair::{apply, discard, suggest};
