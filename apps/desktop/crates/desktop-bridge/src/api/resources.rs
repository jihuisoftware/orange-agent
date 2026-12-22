//! Resource accounting and user-selected conversation snapshots. No client path input.
use super::host::BridgeError;
use crate::host::{resources, studio::snapshots};

#[derive(Debug, Clone)]
pub struct LocalResources {
    pub available_bytes: Option<String>,
    pub reserve_bytes: String,
    pub journals_bytes: String,
    pub models_bytes: String,
    pub staging_bytes: String,
    pub backups_bytes: String,
    pub reusable_bytes: String,
    pub backup_count: u32,
    pub orphan_count: u32,
    pub orphan_bytes: String,
    pub orphan_digest: String,
    pub elapsed_ms: u32,
}

#[derive(Debug, Clone)]
pub struct SessionBackup {
    pub id: String,
    pub revision: String,
    pub session_revision: String,
    pub created_unix: String,
    pub turns: u32,
    pub bytes: u32,
    pub valid: bool,
}
pub async fn inspect_local_resources(handle: String) -> Result<LocalResources, BridgeError> {
    resources::inspect(handle).await
}
pub async fn check_local_resources(handle: String) -> Result<u32, BridgeError> {
    resources::check(handle).await
}
pub async fn inspect_session_backups(
    handle: String,
    session: String,
) -> Result<Vec<SessionBackup>, BridgeError> {
    snapshots::list(handle, session).await
}
pub async fn backup_session(
    handle: String,
    session: String,
    revision: String,
) -> Result<String, BridgeError> {
    snapshots::create(handle, session, revision).await
}
pub async fn restore_session_backup(
    handle: String,
    id: String,
    revision: String,
    session_revision: String,
) -> Result<String, BridgeError> {
    snapshots::restore(handle, id, revision, session_revision).await
}
pub async fn forget_session_backup(
    handle: String,
    id: String,
    revision: String,
) -> Result<(), BridgeError> {
    snapshots::forget(handle, id, revision).await
}
pub async fn clean_orphan_backups(handle: String, digest: String) -> Result<u32, BridgeError> {
    snapshots::clean(handle, digest).await
}

/// Inventory entries come only from the four fixed desktop descriptors.
pub struct WeightCacheItem {
    pub kind: String,
    pub filename: String,
    pub sha256: String,
    pub installed_bytes: Option<String>,
    pub partial_bytes: Option<String>,
}
pub struct WeightRemoval {
    pub ticket: String,
    pub digest: String,
    pub filename: String,
    pub sha256: String,
    pub temporary: bool,
    pub bytes: String,
    pub files: u32,
}
pub async fn weight_cache_items(handle: String) -> Result<Vec<WeightCacheItem>, BridgeError> {
    crate::host::weights::items(handle).await
}
pub async fn review_weight_removal(
    handle: String,
    kind: String,
    temporary: bool,
) -> Result<WeightRemoval, BridgeError> {
    crate::host::weights::review(handle, kind, temporary).await
}
pub async fn cancel_weight_removal(handle: String, ticket: String) -> Result<(), BridgeError> {
    crate::host::weights::cancel(handle, ticket).await
}
pub async fn confirm_weight_removal(
    handle: String,
    ticket: String,
    digest: String,
) -> Result<String, BridgeError> {
    crate::host::weights::confirm(handle, ticket, digest).await
}
