//! Require the original live memory session, exact versions, explicit
//! receipts, and one device approval. No prompt copy in the device journal.
use super::*;
use crate::api::owned_node::{OwnedReview, OwnedTask};
use crate::host::{gateway, owned_node};

pub(in crate::host) struct Selection {
    query: Query,
    receipts: Vec<String>,
    guard: crate::actor::memory::ReplyGuard,
}

pub(in crate::host) struct Dispatch {
    pub(in crate::host) seal: String,
    grant: Option<workspace::WorkspaceGrant>,
    expires: Option<i64>,
    guard: crate::actor::memory::ReplyGuard,
}
impl Dispatch {
    pub(in crate::host) fn check(&self) -> Result<()> {
        self.guard.check()?;
        ensure_live(self.expires)?;
        live(&self.grant)
    }
}

impl Selection {
    fn capture(handle: &str, query: Query, receipts: Vec<String>) -> Result<Self> {
        let guard = crate::actor::memory::capture(handle, &query.selection)?;
        Ok(Self {
            query,
            receipts,
            guard,
        })
    }
    fn build(&self, host: &Host, rt: &Runtime) -> Result<(Context, String)> {
        self.guard.check()?;
        let q = &self.query;
        gateway::allow_outbound(&q.question)?;
        let ctx = candidates(host, rt, q)?;
        let base = selected_prompt(&ctx.hits, &self.receipts, &q.question)?;
        verify_declarations(host, rt, q, &ctx, &self.receipts, true)?;
        let prompt = format!(
            "Answer in the question's language. Cite the supplied memory numbers in brackets.\n{base}"
        );
        if prompt.len() > 3000 {
            return Err(failure("CHAT_LIMIT"));
        }
        gateway::allow_outbound(&prompt)?;
        live(&ctx.workspace)?;
        ensure_live(ctx.expires)?;
        self.guard.check()?;
        Ok((ctx, prompt))
    }
    fn seal(&self, peer: &str) -> Result<String> {
        Ok(hash(
            serde_json::to_vec(&(
                "personal-device-recall-v1",
                peer,
                &self.query.project_id,
                &self.query.project_revision,
                &self.query.question,
                &self.receipts,
                &self.query.selection.scope_id,
                &self.query.selection.session_token,
                &self.query.selection.sources.workspace_ids,
                &self.query.selection.sources.memory_tokens,
            ))
            .map_err(storage)?,
        ))
    }
    pub(in crate::host) fn authorize(
        self,
        host: &Host,
        rt: &Runtime,
        view: &OwnedReview,
    ) -> Result<Dispatch> {
        let (ctx, prompt) = self.build(host, rt)?;
        if view.question.as_deref() != Some(prompt.as_str())
            || view.output_limit != Some(256)
            || view.model_sha256 != owned_node::QWEN35_9B
            || view.backend != "nvidia-llama.cpp"
        {
            return Err(stale());
        }
        Ok(Dispatch {
            seal: self.seal(&view.peer)?,
            grant: ctx.workspace,
            expires: ctx.expires,
            guard: self.guard,
        })
    }
}

pub(crate) async fn preview(
    handle: String,
    peer: String,
    query: Query,
    receipts: Vec<String>,
) -> Result<OwnedReview> {
    let selection = Selection::capture(&handle, query, receipts)?;
    let owner = handle.clone();
    let (selection, prompt) = crate::actor::call(handle.clone(), move |registry, rt| {
        let (_, prompt) = selection.build(registry.current(&owner)?, rt)?;
        Ok((selection, prompt))
    })
    .await?;
    owned_node::review_recall(handle, peer, prompt, selection).await
}

pub(crate) async fn inspect(
    handle: String,
    peer: String,
    task: String,
    query: Query,
    receipts: Vec<String>,
) -> Result<OwnedTask> {
    let selection = Selection::capture(&handle, query, receipts)?;
    let seal = selection.seal(&peer)?;
    let owner = handle.clone();
    let selection = crate::actor::call(handle.clone(), move |registry, rt| {
        selection.build(registry.current(&owner)?, rt)?;
        Ok(selection)
    })
    .await?;
    let answer = owned_node::recall_result(handle.clone(), peer, task, seal).await?;
    let owner = handle.clone();
    let (selection, ctx) = crate::actor::call(handle, move |registry, rt| {
        let (ctx, _) = selection.build(registry.current(&owner)?, rt)?;
        Ok((selection, ctx))
    })
    .await?;
    selection.guard.check()?;
    live(&ctx.workspace)?;
    ensure_live(ctx.expires)?;
    Ok(answer)
}
