//! A trusted local host, not an autonomous approval authority. Each advance does
//! at most one model dispatch or one approved filesystem operation. Network model
//! implementations are injected by the application; no paid fallback is provided.
mod contracts;
pub mod diagnosis;
mod memory;
pub use memory::{
    AgentMemoryApproval, AgentMemoryPreview, ManagedMemoryPage, ManagedMemoryReview,
    MemoryManagementAuthority, MemoryProvenance, MemoryReadSelection, MemoryRecovery, MemorySource,
    VerifiedMemoryPage, VerifiedMemoryRead,
};
mod creation;
mod editing;
mod model_observation;
pub use editing::EditRequirement;
#[cfg(target_vendor = "apple")]
pub(crate) use editing::HistoryAccess;
#[cfg(target_vendor = "apple")]
pub use editing::{EditingApproval, EditingAuthority, PatchRecoveryOutcome, ResolvedPatchDecision};
pub use model_observation::ModelObservation;
pub(crate) mod attribution;
pub(crate) mod derived;
mod questions;
pub(crate) mod quoted;
pub(crate) mod routing;
use orange_protocol::provider_route::ProviderRoute;
mod verbatim;
use crate::workspace::creation::CreateFileGrant;
pub use creation::{AgentAuthority, CreationApproval, CreationRequirement};
pub use questions::PendingUserQuestion;

use crate::{
    Journal, JournalError, Operation,
    agent_request::AgentRequest,
    workspace::{self, WorkspaceError, WorkspaceGrant, WorkspaceRequest},
};
use orange_protocol::{
    model::{GenerateRequest, Message, ResponseCandidate, Role},
    request_digest, valid_id,
};
use rusqlite::{OptionalExtension, TransactionBehavior, params};
use serde::{Deserialize, Serialize};
use std::{
    future::Future,
    pin::Pin,
    time::{Duration, SystemTime, UNIX_EPOCH},
};
use tokio::sync::watch;

pub type ModelFuture<'a> =
    Pin<Box<dyn Future<Output = Result<ResponseCandidate, GatewayFailure>> + Send + 'a>>;
pub type ObservedModelFuture<'a> = Pin<
    Box<
        dyn Future<Output = Result<ResponseCandidate, orange_protocol::model::GatewayIssue>>
            + Send
            + 'a,
    >,
>;
/// Implemented only by trusted adapters. Implementations must never execute tools.
pub trait ModelGateway {
    /// Observed identity of the actual adapter and credential scope. Unbound legacy adapters cannot serve a route-pinned Run.
    fn observed_route(&self) -> Option<&ProviderRoute> {
        None
    }

    fn generate<'a>(
        &'a self,
        request: &'a GenerateRequest,
        cancel: watch::Receiver<bool>,
    ) -> ModelFuture<'a>;
    fn generate_observed<'a>(
        &'a self,
        request: &'a GenerateRequest,
        cancel: watch::Receiver<bool>,
    ) -> ObservedModelFuture<'a> {
        let pending = self.generate(request, cancel);
        Box::pin(async move {
            pending
                .await
                .map_err(|_| orange_protocol::model::GatewayIssue::Unclassified)
        })
    }
    /// A trusted adapter can constrain a retry to verified source bytes. All returned candidates still pass host validation.
    fn generate_verbatim_retry<'a>(
        &'a self,
        request: &'a GenerateRequest,
        cancel: watch::Receiver<bool>,
        _source: &'a str,
    ) -> ObservedModelFuture<'a> {
        self.generate_observed(request, cancel)
    }
}
// This signals adapter-owned work; it is not evidence of provider drain.
struct ModelCallCancellation(watch::Sender<bool>);
impl Drop for ModelCallCancellation {
    fn drop(&mut self) {
        self.0.send_replace(true);
    }
}
#[derive(Debug, thiserror::Error)]
#[error("model call did not return a validated complete response")]
pub struct GatewayFailure;
#[derive(Debug, thiserror::Error)]
pub enum EngineError {
    #[error("twenty local schedule consents are already active for this owner")]
    ScheduleCapacity,
    #[error(transparent)]
    ForkLimit(#[from] ForkLimit),
    #[error(transparent)]
    Journal(#[from] JournalError),
    #[error(transparent)]
    Storage(#[from] rusqlite::Error),
    #[error(transparent)]
    Workspace(#[from] WorkspaceError),
    #[error("invalid host configuration or stored payload")]
    Invalid,
    #[error("run is unavailable to this actor")]
    Forbidden,
    #[error("operation requires explicit current user approval")]
    ApprovalRequired,
    #[error("prior execution needs reconciliation; automatic replay denied")]
    RecoveryRequired,
    #[error("host execution environment does not support this operation")]
    ExecutionEnvironmentUnavailable,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RunConfig {
    pub owner: String,
    pub run_id: String,
    pub policy: String,
    pub environment: String,
    pub model_version: String,
    pub max_steps: u32,
    pub max_invocations: u32,
    pub max_output_tokens: u32,
    pub deadline_unix: i64,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Phase {
    PausePending,
    Paused,
    Ready,
    ModelPending,
    ToolsPending,
    AwaitingUser,
    Completed,
    Cancelled,
    Limited,
    Failed,
    RecoveryRequired,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PendingApproval {
    pub operation_id: String,
    pub call_id: String,
    pub request: AgentRequest,
    pub argument_digest: String,
    pub tool_version: String,
    pub environment: String,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RunView {
    pub run_id: String,
    pub phase: Phase,
    pub invocations: u32,
    pub steps: u32,
    pub pending: Vec<PendingApproval>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub user_question: Option<PendingUserQuestion>,
    pub final_text: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub source_references: Vec<crate::skills::SourceReference>,
    pub failure: Option<String>,
}
enum SkillStart<'a> {
    Standard,
    LocalModel(&'a orange_protocol::local_model::LocalModelIdentity),
    Verbatim(&'a str),
}

struct StoredRun {
    derived: bool,
    verbatim_read_path: Option<String>,
    quoted_paths: Option<Vec<String>>,
    skill: Option<crate::skills::BoundSkill>,
    config: RunConfig,
    messages: Vec<Message>,
    phase: String,
    invocations: u32,
    steps: u32,
    active: Option<String>,
    user_questions: bool,
    creation: Option<creation::CreationRequirement>,
    editing: Option<editing::EditRequirement>,
    memories: Vec<crate::memory::MemoryCapability>,
    memory_read_version: u8,
}
type StoredRunRow = (String, String, String, u32, u32, Option<String>, bool);
#[derive(Debug, Clone)]
struct StoredOperation {
    id: String,
    invocation: String,
    request: AgentRequest,
    digest: String,
    version: String,
    call_id: String,
    state: String,
    model_result: Option<String>,
    environment: String,
}
impl StoredOperation {
    fn operation<'a>(&'a self, c: &'a RunConfig) -> Operation<'a> {
        Operation {
            id: &self.id,
            owner: &c.owner,
            run: &c.run_id,
            invocation: &self.invocation,
            argument_digest: &self.digest,
            tool_version: &self.version,
            environment: &self.environment,
            policy_version: &c.policy,
            requires_approval: true,
        }
    }
}
fn encode<T: Serialize>(value: &T) -> Result<String, EngineError> {
    serde_json::to_string(value).map_err(|_| EngineError::Invalid)
}
fn digest<T: Serialize>(kind: &str, value: &T) -> Result<String, EngineError> {
    request_digest(kind, value).map_err(|_| EngineError::Invalid)
}
#[cfg(test)]
tokio::task_local! { static TEST_WALL_SECONDS:std::cell::Cell<i64>; }
fn now() -> Result<i64, EngineError> {
    #[cfg(test)]
    if let Ok(t) = TEST_WALL_SECONDS.try_with(std::cell::Cell::get) {
        return Ok(t);
    }

    i64::try_from(
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_err(|_| EngineError::Invalid)?
            .as_secs(),
    )
    .map_err(|_| EngineError::Invalid)
}

mod forks;
pub use forks::{ForkFamily, ForkLimit, ForkOrigin};
pub(crate) use forks::{family_for_owner, validate_fork_family, validate_fork_schema};

pub(crate) mod host_protocol;
pub mod input_queue;
pub mod pause;
pub(crate) mod tool_views;

enum StartBinding<'a> {
    Derived(&'a derived::DerivedSource<'a>),
    RoutedThread(&'a orange_protocol::agent_host::ThreadId, &'a ProviderRoute),
    Thread(
        &'a orange_protocol::agent_host::ThreadId,
        Option<&'a [String]>,
    ),
    Plain,
    Skill(
        &'a crate::skills::SkillPin,
        &'a crate::skills::SkillTemplate,
        i64,
        Option<&'a str>,
    ),
    Scheduled(
        &'a crate::skills::SkillPin,
        &'a crate::skills::SkillTemplate,
        i64,
        &'a crate::schedules::ScheduleAdmission,
    ),
    Fork(&'a ForkOrigin),
}

impl Journal {
    /// Registration never grants filesystem access. The independent grant must
    /// already have been created by the trusted interactive layer.
    pub fn start_agent(
        &mut self,
        config: &RunConfig,
        messages: Vec<Message>,
        grant: &WorkspaceGrant,
    ) -> Result<RunView, EngineError> {
        self.start_agent_mode(config, messages, AgentAuthority::read(grant), false)
    }
    /// Only a trusted host that can present and durably answer questions opts in.
    pub fn start_agent_interactive(
        &mut self,
        config: &RunConfig,
        messages: Vec<Message>,
        grant: &WorkspaceGrant,
    ) -> Result<RunView, EngineError> {
        self.start_agent_mode(config, messages, AgentAuthority::read(grant), true)
    }
    fn start_agent_mode(
        &mut self,
        config: &RunConfig,
        messages: Vec<Message>,
        authority: AgentAuthority<'_>,
        user_questions: bool,
    ) -> Result<RunView, EngineError> {
        self.start_agent_protocol(
            config,
            messages,
            authority,
            user_questions,
            1,
            StartBinding::Plain,
        )
    }
    pub fn start_agent_skill(
        &mut self,
        config: &RunConfig,
        pin: &crate::skills::SkillPin,
        input: String,
        grant: &WorkspaceGrant,
    ) -> Result<RunView, EngineError> {
        self.start_agent_skill_reviewed(config, pin, None, input, grant)
    }

    /// A UI passes its displayed activation revision. Older callers resolve it at request time.
    pub fn start_agent_skill_reviewed(
        &mut self,
        config: &RunConfig,
        pin: &crate::skills::SkillPin,
        expected_revision: Option<i64>,
        input: String,
        grant: &WorkspaceGrant,
    ) -> Result<RunView, EngineError> {
        self.start_skill_with_authority(
            config,
            pin,
            expected_revision,
            input,
            AgentAuthority::read(grant),
            SkillStart::Standard,
        )
    }

    pub fn start_verbatim_source_skill(
        &mut self,
        config: &RunConfig,
        pin: &crate::skills::SkillPin,
        revision: Option<i64>,
        input: String,
        grant: &WorkspaceGrant,
        path: &str,
    ) -> Result<RunView, EngineError> {
        self.start_skill_with_authority(
            config,
            pin,
            revision,
            input,
            AgentAuthority::read(grant),
            SkillStart::Verbatim(path),
        )
    }

    #[cfg(target_vendor = "apple")]
    pub fn start_agent_patch_skill(
        &mut self,
        config: &RunConfig,
        pin: &crate::skills::SkillPin,
        expected_revision: Option<i64>,
        input: String,
        authority: EditingAuthority<'_>,
    ) -> Result<RunView, EngineError> {
        if authority.create.is_some() || pin.id != "orange.reviewed-patch" {
            return Err(EngineError::Forbidden);
        }
        self.start_skill_with_authority(
            config,
            pin,
            expected_revision,
            input,
            authority.internal(),
            SkillStart::Standard,
        )
    }

    /// Called by a host that obtained these model facts from its authenticated local service.
    pub fn start_agent_skill_on_local_model(
        &mut self,
        config: &RunConfig,
        pin: &crate::skills::SkillPin,
        expected_revision: Option<i64>,
        input: String,
        authority: AgentAuthority<'_>,
        model: &orange_protocol::local_model::LocalModelIdentity,
    ) -> Result<RunView, EngineError> {
        if authority.create.is_some()
            || !authority.memories.is_empty()
            || !authority.source_workspaces.is_empty()
            || !authority.source_memories.is_empty()
            || model.connection_id().map_err(|_| EngineError::Invalid)? != config.model_version
        {
            return Err(EngineError::Forbidden);
        }
        self.start_skill_with_authority(
            config,
            pin,
            expected_revision,
            input,
            authority,
            SkillStart::LocalModel(model),
        )
    }

    fn start_skill_with_authority(
        &mut self,
        config: &RunConfig,
        pin: &crate::skills::SkillPin,
        expected_revision: Option<i64>,
        input: String,
        authority: AgentAuthority<'_>,
        mode: SkillStart<'_>,
    ) -> Result<RunView, EngineError> {
        let (model, verbatim) = match mode {
            SkillStart::Standard => (None, None),
            SkillStart::LocalModel(identity) => (Some(identity), None),
            SkillStart::Verbatim(path) => (None, Some(path)),
        };
        let (template, revision) = self.resolve_skill(&config.owner, pin)?;
        let model_ok = match (template.required_model_profile(), model) {
            (None, _) => true,
            (Some(_), Some(model)) => model.matches_local_7b().map_err(|_| EngineError::Invalid)?,
            (Some(profile), None) => profile == config.model_version,
        };
        if !model_ok || expected_revision.is_some_and(|r| r != revision) {
            return Err(EngineError::Forbidden);
        }
        let messages = template.messages(input)?;
        self.start_agent_protocol(
            config,
            messages,
            authority,
            false,
            1,
            StartBinding::Skill(pin, &template, revision, verbatim),
        )
    }
    pub(crate) fn start_scheduled_summary(
        &mut self,
        config: &RunConfig,
        access: &WorkspaceGrant,
        claim: &crate::schedules::ScheduleAdmission,
        input: String,
        pin: &crate::skills::SkillPin,
        expected: i64,
    ) -> Result<RunView, EngineError> {
        let (template, revision) = self.resolve_skill(&config.owner, pin)?;
        if revision != expected
            || template.id != "orange.text-summary"
            || !template.tools.is_empty()
        {
            return Err(EngineError::Forbidden);
        }
        let messages = template.messages(input)?;
        self.start_agent_protocol(
            config,
            messages,
            AgentAuthority::read(access),
            false,
            1,
            StartBinding::Scheduled(pin, &template, revision, claim),
        )
    }

    fn start_agent_protocol(
        &mut self,
        config: &RunConfig,
        messages: Vec<Message>,
        authority: AgentAuthority<'_>,
        user_questions: bool,
        memory_read_version: u8,
        binding: StartBinding<'_>,
    ) -> Result<RunView, EngineError> {
        let derived = match &binding {
            StartBinding::Derived(v) => Some(*v),
            _ => None,
        };
        let (thread, quoted_paths) = match &binding {
            StartBinding::Derived(v) => (Some(v.thread), None),
            StartBinding::Thread(id, paths) => (Some(*id), *paths),
            StartBinding::RoutedThread(id, _) => (Some(*id), None),
            _ => (None, None),
        };
        let model_route = match &binding {
            StartBinding::Derived(v) => Some(v.route),
            StartBinding::RoutedThread(_, route) => {
                routing::validate(route, &config.model_version)?;
                Some(*route)
            }
            _ => None,
        };
        let (skill, verbatim, fork, scheduled) = match binding {
            StartBinding::Plain | StartBinding::Thread(..) | StartBinding::RoutedThread(..) => {
                (None, None, None, None)
            }
            StartBinding::Skill(pin, template, revision, path) => {
                (Some((pin, template, revision)), path, None, None)
            }
            StartBinding::Derived(v) => (None, None, Some(v.origin), None),
            StartBinding::Fork(origin) => (None, None, Some(origin), None),
            StartBinding::Scheduled(pin, template, revision, claim) => {
                (Some((pin, template, revision)), None, None, Some(claim))
            }
        };
        if !matches!(memory_read_version, 1 | 2)
            || (memory_read_version == 2 && authority.memories.is_empty())
        {
            return Err(EngineError::Invalid);
        }
        let grant = authority.read;
        let creation = authority.create;
        let edit = authority.edit;
        let memories = self.memory_requirements(config, authority.memories)?;
        if ![
            &config.owner,
            &config.run_id,
            &config.policy,
            &config.environment,
            &config.model_version,
        ]
        .iter()
        .all(|s| valid_id(s))
            || !(1..=50).contains(&config.max_steps)
            || !(1..=100).contains(&config.max_invocations)
            || config.deadline_unix <= now()?
            || config.deadline_unix > now()?.saturating_add(86400)
            || messages.is_empty()
            || messages
                .iter()
                .any(|m| !matches!(m.role, Role::System | Role::User))
        {
            return Err(EngineError::Invalid);
        }
        if let Some(path) = verbatim {
            workspace::components(path, false).map_err(|_| EngineError::Invalid)?;
            if !skill.is_some_and(|(_, template, _)| {
                template.requires_sources()
                    && !template.requires_edit_grant()
                    && template.required_model_profile().is_none()
            }) {
                return Err(EngineError::Invalid);
            }
        }
        check_grant(config, grant)?;
        self.check_registered_run_root(config, grant)?;
        let creation_binding = if let Some(cap) = creation {
            self.check_creation_permission(cap)
                .map_err(creation::error)?;
            creation::check_pair(config, grant, cap)?;
            Some(creation::CreationRequirement::from_grant(cap))
        } else {
            None
        };
        let edit_binding = self.edit_start_binding(config, grant, edit)?;
        if skill.is_some_and(|(_, template, _)| {
            template.requires_edit_grant() != edit_binding.is_some()
        }) {
            return Err(EngineError::Forbidden);
        }
        let config_json = verbatim::encode_config(config, verbatim)?;
        let config_digest = if memory_read_version == 2 {
            digest(
                "run-config-memory-discovery-v2",
                &(
                    config,
                    &messages,
                    user_questions,
                    &creation_binding,
                    &edit_binding,
                    &memories,
                    memory_read_version,
                ),
            )?
        } else if !memories.is_empty() {
            digest(
                "run-config-memory-v1",
                &(
                    config,
                    &messages,
                    user_questions,
                    &creation_binding,
                    &edit_binding,
                    &memories,
                ),
            )?
        } else if let Some(binding) = &edit_binding {
            digest(
                "run-config-edit-v1",
                &(
                    config,
                    &messages,
                    user_questions,
                    &creation_binding,
                    binding,
                ),
            )?
        } else if let Some(binding) = &creation_binding {
            digest(
                "run-config-create-v1",
                &(config, &messages, user_questions, binding),
            )?
        } else if user_questions {
            digest("run-config-interactive-v1", &(config, &messages))?
        } else {
            digest("run-config-v1", &(config, &messages))?
        };
        let config_digest = if let Some(path) = verbatim {
            digest("run-config-verbatim-v1", &(&config_digest, path))?
        } else {
            config_digest
        };
        let config_digest = match derived {
            Some(v) => digest(
                "run-config-derived.v1",
                &(&config_digest, v.purpose, &v.invocation, &v.answer_sha256),
            )?,
            None => config_digest,
        };
        let config_digest = match model_route {
            Some(route) => digest("run-config-model-route.v1", &(&config_digest, route))?,
            None => config_digest,
        };
        let config_digest = match quoted_paths {
            Some(paths) => digest("run-config-ordered-quotations.v1", &(&config_digest, paths))?,
            None => config_digest,
        };
        let config_digest = match skill {
            Some((pin, _, _)) => digest("run-config-skill-v1", &(&config_digest, pin))?,
            None => config_digest,
        };
        let config_digest = match fork {
            Some(origin) => digest("run-config-fork-v1", &(&config_digest, origin))?,
            None => config_digest,
        };
        let config_digest = if let Some(claim) = scheduled {
            digest(
                "run-config-local-schedule.v1",
                &(&config_digest, &claim.occurrence_id, &claim.activation_id),
            )?
        } else {
            config_digest
        };
        let config_digest = if let Some(id) = thread {
            digest(
                "run-config-explicit-thread.v1",
                &(&config_digest, id.as_str()),
            )?
        } else {
            config_digest
        };
        let mut request = make_request_mode(
            config,
            "validation",
            messages.clone(),
            user_questions,
            creation_binding.is_some(),
            edit_binding.is_some(),
            MemoryToolSelection {
                bindings: &memories,
                version: memory_read_version,
            },
        );
        if let Some((_, template, _)) = skill {
            request.tools.retain(|t| template.tools.contains(&t.name));
            if request.tools.len() != template.tools.len() {
                return Err(EngineError::Invalid);
            }
        }
        request.validate().map_err(|_| EngineError::Invalid)?;
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let registered:Option<(String,bool)>=tx.query_row("SELECT workspace_id,active FROM local_workspaces WHERE owner=? AND environment=? AND policy=?",params![config.owner,config.environment,config.policy],|r|Ok((r.get(0)?,r.get(1)?))).optional()?;
        if registered.as_ref().is_some_and(|(_, active)| !*active) {
            return Err(JournalError::Revoked.into());
        }
        let old: Option<String> = tx
            .query_row(
                "SELECT config_digest FROM runtime_runs WHERE run_id=?",
                [&config.run_id],
                |r| r.get(0),
            )
            .optional()?;
        if let Some(origin) = fork {
            forks::authorize(&tx, config, origin, grant, old.is_some(), derived.is_some())?;
        }
        if scheduled.is_some() && old.is_some() {
            return Err(JournalError::Conflict.into());
        }
        if let Some(old) = old {
            if skill.is_some()
                && !crate::skills::for_run(&tx, &config.run_id)?.is_some_and(|s| s.current)
            {
                return Err(EngineError::Forbidden);
            }
            if old != config_digest {
                return Err(JournalError::Conflict.into());
            }
            tx.commit()?;
            return self.agent_view(&config.owner, &config.run_id);
        }
        for binding in memories.iter().filter(|v| v.write) {
            let unresolved:bool=tx.query_row("SELECT EXISTS(SELECT 1 FROM runtime_memory_operations m JOIN operations o USING(operation_id) WHERE m.scope_id=? AND o.owner=? AND o.state IN('dispatching','unknown') AND json_extract(o.request_json,'$.tool')='memory_write')",params![binding.scope_id,config.owner],|r|r.get(0))?;
            if unresolved {
                return Err(EngineError::RecoveryRequired);
            }
        }
        let quarantine:bool=tx.query_row("SELECT EXISTS(SELECT 1 FROM operations WHERE environment=?1 AND state IN('unknown','dispatching') UNION SELECT 1 FROM runtime_runs WHERE environment=?1 AND phase='recovery_required' UNION SELECT 1 FROM runtime_invocations i JOIN runtime_runs r USING(run_id) WHERE r.environment=?1 AND i.state IN('unknown','dispatched'))",[&config.environment],|r|r.get(0))?;
        if quarantine {
            return Err(EngineError::RecoveryRequired);
        }
        if registered.is_some()
            && crate::workspaces::quarantined(&tx, &config.owner, grant.resource_identity())?
        {
            return Err(EngineError::RecoveryRequired);
        }
        if let Some(id) = thread {
            let exists:bool=tx.query_row("SELECT EXISTS(SELECT 1 FROM agent_threads WHERE owner=? AND thread_id=? AND origin='explicit')",params![config.owner,id.as_str()],|r|r.get(0))?;
            if !exists {
                return Err(EngineError::Forbidden);
            }
            tx.execute(
                "INSERT INTO agent_thread_runs(run_id,owner,thread_id) VALUES(?,?,?)",
                params![config.run_id, config.owner, id.as_str()],
            )?;
        }
        tx.execute(
            "INSERT INTO runs(run_id,owner,policy,active) VALUES(?,?,?,1)",
            params![config.run_id, config.owner, config.policy],
        )?;
        tx.execute("INSERT INTO runtime_runs(run_id,config,config_digest,environment,messages,phase,quoted_paths,model_route) VALUES(?,?,?,?,?,'ready',?,?)",params![config.run_id,config_json,config_digest,config.environment,encode(&messages)?,quoted_paths.map(serde_json::to_string).transpose().map_err(|_|EngineError::Invalid)?,model_route.map(encode).transpose()?])?;
        if let Some((pin, _, revision)) = skill {
            crate::skills::bind(&tx, &config.owner, &config.run_id, pin, revision)?;
        }
        tx.execute(
            "INSERT INTO runtime_memory_protocol VALUES(?,?)",
            params![config.run_id, memory_read_version],
        )?;
        for binding in &memories {
            tx.execute(
                "INSERT INTO runtime_memory_capabilities VALUES(?,?,?,?,?)",
                params![
                    config.run_id,
                    binding.scope_id,
                    binding.revision,
                    binding.write,
                    binding.environment
                ],
            )?;
        }
        if user_questions {
            tx.execute(
                "INSERT INTO runtime_capabilities(run_id,user_questions) VALUES(?,1)",
                [&config.run_id],
            )?;
        }
        if let Some(binding) = &creation_binding {
            tx.execute("INSERT INTO runtime_creation_capabilities(run_id,consent_id,consent_version,environment) VALUES(?,?,?,?)",params![config.run_id,binding.consent_id,binding.version,binding.environment])?;
        }
        if let Some(binding) = &edit_binding {
            tx.execute("INSERT INTO runtime_edit_capabilities(run_id,consent_id,consent_version,environment) VALUES(?,?,?,?)",params![config.run_id,binding.consent_id,binding.version,binding.environment])?;
        }
        let consent = registered.as_ref().map(|(id, _)| id.clone());
        let consent_version: Option<i64> = if let Some(id) = &consent {
            Some(tx.query_row(
                "SELECT version FROM local_workspaces WHERE workspace_id=?",
                [id],
                |r| r.get(0),
            )?)
        } else {
            None
        };
        tx.execute(
            "INSERT INTO runtime_workspace_roots VALUES(?,?,?,?,?,?,?)",
            params![
                config.run_id,
                config.owner,
                config.environment,
                config.policy,
                grant.resource_identity(),
                consent,
                consent_version
            ],
        )?;
        if let Some((workspace, _)) = registered {
            tx.execute(
                "INSERT INTO run_workspaces(run_id,workspace_id) VALUES(?,?)",
                params![config.run_id, workspace],
            )?;
        }
        tx.execute(
            "INSERT INTO events(run_id,kind) VALUES(?,'run.started')",
            [&config.run_id],
        )?;
        if let Some(claim) = scheduled {
            claim.link(&tx, config)?;
        }
        if let Some(origin) = fork {
            forks::record(&tx, config, origin)?;
            if let Some(v) = derived {
                tx.execute(
                    "INSERT INTO agent_derived_runs VALUES(?,?,?,?)",
                    params![
                        config.run_id,
                        v.invocation,
                        v.purpose.as_str(),
                        v.answer_sha256
                    ],
                )?;
            }
        }
        tx.commit()?;
        self.agent_view(&config.owner, &config.run_id)
    }
    fn check_registered_run_root(
        &self,
        c: &RunConfig,
        grant: &WorkspaceGrant,
    ) -> Result<(), EngineError> {
        let value:Option<(String,String,String,String)>=self.connection.query_row("SELECT owner,environment,policy,resource FROM runtime_workspace_roots WHERE run_id=?",[&c.run_id],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?))).optional()?;
        if value.is_some_and(|(owner, environment, policy, resource)| {
            owner != c.owner
                || environment != c.environment
                || policy != c.policy
                || resource != grant.resource_identity()
        }) {
            return Err(EngineError::Forbidden);
        }
        Ok(())
    }
    fn stored_run(&self, owner: &str, run: &str) -> Result<StoredRun, EngineError> {
        let row:Option<StoredRunRow>=self.connection.query_row("SELECT config,messages,phase,invocations,steps,active_invocation,COALESCE((SELECT user_questions FROM runtime_capabilities c WHERE c.run_id=runtime_runs.run_id),0) FROM runtime_runs JOIN runs USING(run_id) WHERE run_id=? AND owner=?",params![run,owner],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?,r.get(4)?,r.get(5)?,r.get(6)?))).optional()?;
        let (config, messages, phase, invocations, steps, active, user_questions) =
            row.ok_or(EngineError::Forbidden)?;
        let (config, verbatim_read_path) = verbatim::decode_config(&config)?;
        Ok(StoredRun {
            derived: self.connection.query_row(
                "SELECT EXISTS(SELECT 1 FROM agent_derived_runs WHERE run_id=?)",
                [run],
                |r| r.get(0),
            )?,
            verbatim_read_path,
            quoted_paths: quoted::paths(&self.connection, run)?,
            skill: crate::skills::for_run(&self.connection, run)?,
            config,
            messages: serde_json::from_str(&messages).map_err(|_| EngineError::Invalid)?,
            phase,
            invocations,
            steps,
            active,
            user_questions,
            creation: self.creation_binding(run)?,
            editing: self.editing_binding(run)?,
            memories: self.memory_bindings(run)?,
            memory_read_version: self.connection.query_row(
                "SELECT read_version FROM runtime_memory_protocol WHERE run_id=?",
                [run],
                |r| r.get(0),
            )?,
        })
    }
    fn pending_operations(&self, run: &str) -> Result<Vec<StoredOperation>, EngineError> {
        let mut query=self.connection.prepare("SELECT operation_id,invocation,request_json,argument_digest,tool_version,call_id,state,model_result,environment FROM operations WHERE run_id=? AND context_applied=0 AND request_json IS NOT NULL ORDER BY rowid")?;
        let rows = query.query_map([run], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, String>(2)?,
                r.get::<_, String>(3)?,
                r.get::<_, String>(4)?,
                r.get::<_, String>(5)?,
                r.get::<_, String>(6)?,
                r.get::<_, Option<String>>(7)?,
                r.get::<_, String>(8)?,
            ))
        })?;
        rows.map(|row| {
            let (
                id,
                invocation,
                request,
                digest,
                version,
                call_id,
                state,
                model_result,
                environment,
            ) = row?;
            Ok(StoredOperation {
                id,
                invocation,
                request: serde_json::from_str(&request).map_err(|_| EngineError::Invalid)?,
                digest,
                version,
                call_id,
                state,
                model_result,
                environment,
            })
        })
        .collect()
    }
    /// Legacy/metadata access cannot expose content from a memory-capable Run.
    pub fn agent_view(&self, owner: &str, run: &str) -> Result<RunView, EngineError> {
        let mut view = self.agent_view_internal(owner, run)?;
        if self.connection.query_row(
            "SELECT EXISTS(SELECT 1 FROM agent_derived_runs WHERE run_id=?)",
            [run],
            |r| r.get::<_, bool>(0),
        )? || !self.memory_bindings(run)?.is_empty()
            || crate::skills::for_run(&self.connection, run)?.is_some()
            || quoted::paths(&self.connection, run)?.is_some()
        {
            view.pending.clear();
            view.final_text = None;
            view.user_question = None;
        }
        Ok(view)
    }
    fn agent_view_internal(&self, owner: &str, run: &str) -> Result<RunView, EngineError> {
        let stored = self.stored_run(owner, run)?;
        let pending = self
            .pending_operations(run)?
            .into_iter()
            .filter(|o| o.state == "intended")
            .map(|o| PendingApproval {
                operation_id: o.id,
                call_id: o.call_id,
                request: o.request,
                argument_digest: o.digest,
                tool_version: o.version,
                environment: o.environment,
            })
            .collect();
        let (final_text, failure, active):(Option<String>,Option<String>,bool) = self.connection.query_row(
            "SELECT final_text,failure,active FROM runtime_runs JOIN runs USING(run_id) WHERE run_id=?",
            [run],
            |r| Ok((r.get(0)?, r.get(1)?,r.get::<_,bool>(2)?)),
        )?;
        if active && let (Some(paths), Some(text)) = (&stored.quoted_paths, &final_text) {
            quoted::check_completed(&self.connection, run, paths, text)?;
        }
        let user_question = if active && stored.phase == "awaiting_user" {
            Some(
                self.pending_user_question(&stored)?
                    .ok_or(EngineError::Invalid)?,
            )
        } else {
            None
        };
        let underlying = serde_json::from_value(serde_json::Value::String(stored.phase))
            .map_err(|_| EngineError::Invalid)?;
        let phase = pause::display_phase(&self.connection, run, underlying)?;
        Ok(RunView {
            run_id: run.into(),
            phase,
            invocations: stored.invocations,
            steps: stored.steps,
            pending: if active { pending } else { vec![] },
            user_question,
            final_text: if active { final_text } else { None },
            source_references: Vec::new(),
            failure,
        })
    }
    /// Content-bearing UI/recovery reads require a current workspace capability
    /// and current source versions. Metadata-only run summaries remain separate.
    pub async fn agent_view_authorized(
        &self,
        owner: &str,
        run: &str,
        grant: &WorkspaceGrant,
    ) -> Result<RunView, EngineError> {
        self.agent_view_with_memory(owner, run, grant, &[]).await
    }
    pub async fn agent_view_with_memory(
        &self,
        owner: &str,
        run: &str,
        grant: &WorkspaceGrant,
        memories: &[crate::memory::MemoryGrant],
    ) -> Result<RunView, EngineError> {
        self.agent_view_authorized_scopes(
            owner,
            run,
            AgentAuthority::read(grant).with_memory(memories),
        )
        .await
    }
    pub async fn agent_view_authorized_scopes(
        &self,
        owner: &str,
        run: &str,
        authority: AgentAuthority<'_>,
    ) -> Result<RunView, EngineError> {
        let grant = authority.read;
        let memories = authority.memories;
        let stored = self.stored_run(owner, run)?;
        check_grant(&stored.config, grant)?;
        self.check_registered_run_root(&stored.config, grant)?;
        self.check_memory_bindings(&stored, memories)?;
        let view = self.agent_view_internal(owner, run)?;
        if view.final_text.is_some() || !view.pending.is_empty() || view.user_question.is_some() {
            let _leases = self
                .revalidate_sources_authority(&stored.config, authority)
                .await?;
            for op in self
                .pending_operations(run)?
                .iter()
                .filter(|op| op.state == "intended")
            {
                self.intent_contract(&stored.config, op)?;
            }
            check_grant(&stored.config, grant)?;
            let mut result = self.agent_view_internal(owner, run)?;
            if result.final_text.is_some()
                && stored
                    .skill
                    .as_ref()
                    .is_some_and(|s| s.template.requires_sources())
            {
                result.source_references = crate::skills::source_references(&self.connection, run)?;
                if result.source_references.is_empty() {
                    return Err(EngineError::RecoveryRequired);
                }
            }
            check_grant(&stored.config, grant)?;
            return Ok(result);
        }
        Ok(view)
    }
    /// Trusted hosts use this content-free configuration to select the exact
    /// model/policy on recovery. It does not grant workspace or tool access.
    pub fn agent_config(&self, owner: &str, run: &str) -> Result<RunConfig, EngineError> {
        Ok(self.stored_run(owner, run)?.config)
    }
    pub fn agent_workspace_id(
        &self,
        owner: &str,
        run: &str,
    ) -> Result<Option<String>, EngineError> {
        self.stored_run(owner, run)?;
        Ok(self
            .connection
            .query_row(
                "SELECT workspace_id FROM run_workspaces WHERE run_id=?",
                [run],
                |r| r.get(0),
            )
            .optional()?)
    }
    /// Owner is authenticated by the host; the model never receives this method.
    pub fn approve_agent_tool(
        &self,
        owner: &str,
        run: &str,
        operation_id: &str,
        expires_at: i64,
        grant: &WorkspaceGrant,
    ) -> Result<(), EngineError> {
        let stored = self.stored_run(owner, run)?;
        check_grant(&stored.config, grant)?;
        if stored.phase != "tools_pending"
            || expires_at <= now()?
            || expires_at > stored.config.deadline_unix
        {
            return Err(EngineError::ApprovalRequired);
        }
        let op = self
            .pending_operations(run)?
            .into_iter()
            .find(|o| o.id == operation_id && o.state == "intended")
            .ok_or(EngineError::ApprovalRequired)?;
        if matches!(
            op.request,
            AgentRequest::Workspace(WorkspaceRequest::WriteFile(_))
                | AgentRequest::Workspace(WorkspaceRequest::ApplyPatch(_))
                | AgentRequest::Memory(_)
        ) {
            return Err(EngineError::ApprovalRequired);
        }
        let (_, pin) = self.intent_contract(&stored.config, &op)?;
        let tx =
            rusqlite::Transaction::new_unchecked(&self.connection, TransactionBehavior::Immediate)?;
        self.approve(&op.operation(&stored.config), owner, expires_at)?;
        self.record_tool_approval_pin(&op, &pin)?;
        tx.commit()?;
        Ok(())
    }
    fn cancellation_recorded(
        db: &rusqlite::Connection,
        owner: &str,
        run: &str,
    ) -> Result<bool, EngineError> {
        db.query_row(
            "SELECT active=0 AND (
             EXISTS(SELECT 1 FROM runtime_fork_fences WHERE child_run=?1)
             OR EXISTS(SELECT 1 FROM events WHERE run_id=?1 AND kind='run.cancelled'))
             FROM runs WHERE run_id=?1 AND owner=?2",
            params![run, owner],
            |r| r.get(0),
        )
        .optional()?
        .ok_or(EngineError::Forbidden)
    }
    pub fn cancel_agent(
        &mut self,
        owner: &str,
        run: &str,
        grant: &WorkspaceGrant,
    ) -> Result<RunView, EngineError> {
        let stored = self.stored_run(owner, run)?;
        if grant.owner() != owner || grant.environment() != stored.config.environment {
            return Err(EngineError::Forbidden);
        }
        // A fresh grant supplied for a stale Run can also serve a live sibling.
        // The durable cancellation already prevents every further dispatch.
        if Self::cancellation_recorded(&self.connection, owner, run)? {
            return self.agent_view(owner, run);
        }
        grant.request_revoke();
        self.cancel_agent_run(owner, run)
    }
    /// Revoking an owned Run never requires fresh filesystem access. The host
    /// must also signal any in-flight invocation before waiting for this writer.
    pub fn cancel_agent_run(&mut self, owner: &str, run: &str) -> Result<RunView, EngineError> {
        self.stored_run(owner, run)?;
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        if Self::cancellation_recorded(&tx, owner, run)? {
            tx.commit()?;
            return self.agent_view(owner, run);
        }
        tx.execute("UPDATE runs SET active=0 WHERE run_id=?", [run])?;
        tx.execute("UPDATE memory_drafts SET state='invalidated',payload=NULL WHERE actor=? AND json_extract(body,'$.source_run')=? AND state='pending'",params![owner,run])?;
        tx.execute(
            "UPDATE runtime_invocations SET state='unknown' WHERE run_id=? AND state='dispatched'",
            [run],
        )?;
        tx.execute(
            "UPDATE operations SET state='unknown' WHERE run_id=? AND state='dispatching'",
            [run],
        )?;
        tx.execute("UPDATE runtime_runs SET phase='cancelled',failure='cancelled' WHERE run_id=? AND phase!='completed'",[run])?;
        tx.execute(
            "UPDATE runtime_questions SET state='cancelled' WHERE run_id=? AND state='pending'",
            [run],
        )?;
        tx.execute(
            "INSERT INTO events(run_id,kind) VALUES(?,'run.cancelled')",
            [run],
        )?;
        tx.commit()?;
        self.agent_view(owner, run)
    }
    fn stop_agent(&mut self, run: &str, phase: &str, reason: &str) -> Result<(), EngineError> {
        self.stop_agent_observed(run, phase, reason, None)
    }
    fn stop_agent_observed(
        &mut self,
        run: &str,
        phase: &str,
        reason: &str,
        observation: Option<model_observation::DispatchObservation<'_>>,
    ) -> Result<(), EngineError> {
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        if let Some(observation) = observation {
            let elapsed = i64::try_from(observation.started.elapsed().as_millis())
                .map_err(|_| EngineError::Invalid)?;
            let observed=tx.execute("INSERT INTO runtime_model_observations(invocation,kind,observed_at,wait_limit_ms,elapsed_ms,adapter_code)
                SELECT invocation,?,unixepoch(),?,?,? FROM runtime_invocations WHERE invocation=? AND run_id=? AND state='dispatched'",
                params![observation.kind,observation.wait_limit.as_millis() as i64,elapsed,observation.adapter_issue.map(|v|v.as_str()),observation.invocation,run])?;
            if observed != 1 {
                return Err(EngineError::RecoveryRequired);
            }
        }
        tx.execute(
            "UPDATE runtime_runs SET phase=?,failure=? WHERE run_id=?",
            params![phase, reason, run],
        )?;
        tx.execute(
            "UPDATE runtime_invocations SET state='unknown' WHERE run_id=? AND state='dispatched'",
            [run],
        )?;
        tx.execute(
            "UPDATE operations SET state='unknown' WHERE run_id=? AND state='dispatching'",
            [run],
        )?;
        tx.execute(
            "UPDATE runtime_questions SET state='cancelled' WHERE run_id=? AND state='pending'",
            [run],
        )?;
        tx.execute(
            "INSERT INTO events(run_id,kind) VALUES(?,?)",
            params![run, format!("run.{phase}")],
        )?;
        tx.commit()?;
        Ok(())
    }
    /// One bounded transition. Dropping this future leaves a durable dispatch
    /// marker; the next advance/reopen refuses to replay that invocation.
    pub async fn advance_agent<G: ModelGateway>(
        &mut self,
        owner: &str,
        run: &str,
        grant: &WorkspaceGrant,
        gateway: &G,
        cancellation: watch::Receiver<bool>,
    ) -> Result<RunView, EngineError> {
        self.advance_agent_mode(
            owner,
            run,
            creation::Authority {
                read: grant,
                create: None,
                edit: editing::EditAuthority::none(),
                memories: &[],
                source_workspaces: &[],
                source_memories: &[],
            },
            gateway,
            cancellation,
        )
        .await
    }
    async fn advance_agent_mode<G: ModelGateway>(
        &mut self,
        owner: &str,
        run: &str,
        authority: creation::Authority<'_>,
        gateway: &G,
        cancellation: watch::Receiver<bool>,
    ) -> Result<RunView, EngineError> {
        self.advance_agent_bound(owner, run, authority, gateway, cancellation, None)
            .await
    }
    pub(crate) async fn advance_scheduled_summary<G: ModelGateway>(
        &mut self,
        owner: &str,
        run: &str,
        grant: &WorkspaceGrant,
        model_key: &str,
        gateway: &G,
        cancellation: watch::Receiver<bool>,
    ) -> Result<RunView, EngineError> {
        self.advance_agent_bound(
            owner,
            run,
            AgentAuthority::read(grant),
            gateway,
            cancellation,
            Some(model_key),
        )
        .await
    }
    async fn advance_agent_bound<G: ModelGateway>(
        &mut self,
        owner: &str,
        run: &str,
        authority: creation::Authority<'_>,
        gateway: &G,
        mut cancellation: watch::Receiver<bool>,
        schedule_model: Option<&str>,
    ) -> Result<RunView, EngineError> {
        let grant = authority.read;
        let mut stored = self.stored_run(owner, run)?;
        self.check_registered_run_root(&stored.config, grant)?;
        if stored.skill.as_ref().is_some_and(|s| !s.current)
            && matches!(
                stored.phase.as_str(),
                "ready" | "model_pending" | "tools_pending" | "awaiting_user"
            )
        {
            check_grant(&stored.config, grant)?;
            self.stop_agent(run, "cancelled", "skill_disabled")?;
            return self.agent_view(owner, run);
        }
        if !matches!(
            stored.phase.as_str(),
            "ready" | "model_pending" | "tools_pending" | "awaiting_user"
        ) {
            let view = self.agent_view(owner, run)?;
            if stored.skill.is_some()
                || stored.derived
                || stored.quoted_paths.is_some()
                || view.final_text.is_some()
                || !view.pending.is_empty()
                || view.user_question.is_some()
            {
                return self.agent_view_authorized(owner, run, grant).await;
            }
            return Ok(view);
        }
        self.check_schedule_dispatch(owner, run, grant, schedule_model)?;
        self.check_memory_bindings(&stored, authority.memories)?;
        self.check_creation_binding(&stored, grant, authority.create)?;
        self.check_edit_binding(&stored, grant, authority.edit)?;
        if *cancellation.borrow() || cancellation.has_changed().is_err() || grant.is_revoked() {
            return self.cancel_agent(owner, run, grant);
        }
        check_grant(&stored.config, grant)?;
        let active: bool =
            self.connection
                .query_row("SELECT active FROM runs WHERE run_id=?", [run], |r| {
                    r.get(0)
                })?;
        if !active {
            return self.cancel_agent(owner, run, grant);
        }
        if now()? >= stored.config.deadline_unix {
            self.stop_agent(run, "limited", "deadline")?;
            return self.agent_view(owner, run);
        }
        if stored.phase == "model_pending" {
            // The current host only leaves this state after a future is dropped.
            self.stop_agent(run, "recovery_required", "interrupted_model")?;
            grant.request_revoke();
            return self.agent_view(owner, run);
        }
        if pause::held(&self.connection, run)? {
            // Taking a second advance means the previous exclusive model/tool future is no longer running.
            // A dropped, already-dispatched effect must enter recovery even if a pause was requested.
            let interrupted:bool=self.connection.query_row("SELECT EXISTS(SELECT 1 FROM operations WHERE run_id=? AND state IN('unknown','dispatching'))",[run],|r|r.get(0))?;
            if interrupted {
                self.stop_agent(run, "recovery_required", "interrupted_tool")?;
                grant.request_revoke();
            }
            return self.agent_view(owner, run);
        }
        if stored.phase == "awaiting_user" {
            return self.agent_view_authorized(owner, run, grant).await;
        }
        if stored.phase == "tools_pending" {
            let quoted = stored.quoted_paths.is_some();
            self.advance_tool(stored, authority, cancellation).await?;
            if quoted {
                return self.agent_view_authorized(owner, run, grant).await;
            }
            return self.agent_view(owner, run);
        }
        if let Some(required) = self.model_route(owner, run)?
            && gateway.observed_route() != Some(&required)
        {
            return Err(EngineError::Forbidden);
        }
        let (steps, calls) = forks::effective_limits(&self.connection, &stored.config)?;
        if stored.steps >= steps || stored.invocations >= calls {
            self.stop_agent(run, "limited", "execution_budget")?;
            return self.agent_view(owner, run);
        }
        // Revalidate every source before reusing cached content. The result leases
        // remain held through model submission; changed/deleted sources fail closed.
        let lineage = tokio::select! {
            _=cancellation.changed()=>{return self.cancel_agent(owner,run,grant);}
            _=memory::wait_authority_revoked(authority)=>{if authority.read.is_revoked(){return self.cancel_agent(owner,run,grant);}self.stop_agent(run,"recovery_required","memory_permission_revoked")?;return self.agent_view(owner,run);}
            result=tokio::time::timeout(Duration::from_secs(stored.config.deadline_unix.saturating_sub(now()?).max(0) as u64),self.revalidate_sources_authority(&stored.config,authority))=>result.unwrap_or(Err(EngineError::RecoveryRequired)),
        };
        let _leases = match lineage {
            Ok(value) => value,
            Err(_) => {
                self.stop_agent(run, "recovery_required", "source_changed")?;
                return self.agent_view(owner, run);
            }
        };
        if *cancellation.borrow() || cancellation.has_changed().is_err() || grant.is_revoked() {
            return self.cancel_agent(owner, run, grant);
        }
        let invocation = format!("inv-{}", uuid::Uuid::new_v4());
        if now()? >= stored.config.deadline_unix {
            self.stop_agent(run, "limited", "deadline")?;
            return self.agent_view(owner, run);
        }
        let mut catalog = contracts::current(&stored)?;
        let set = quoted::evidence(&self.connection, run, stored.quoted_paths.as_deref())?;
        let ordered_text = set.as_deref().map(quoted::answer);
        let quote = verbatim::source(
            &self.connection,
            &stored.config.run_id,
            stored.verbatim_read_path.as_deref(),
        )?;
        if let Some(paths) = &stored.quoted_paths {
            catalog = quoted::read_catalog(&catalog, paths)?;
        }
        if stored.derived || quote.is_some() || set.is_some() {
            catalog = crate::catalog::ToolCatalog::new(Vec::new())
                .map_err(|_| EngineError::RecoveryRequired)?;
        }
        let (view_revision, catalog) = tool_views::prepare(&self.connection, run, catalog)?;
        let inputs = match input_queue::pending(&self.connection, run, owner) {
            Err(EngineError::RecoveryRequired) => {
                self.stop_agent(run, "recovery_required", "input_integrity")?;
                return Err(EngineError::RecoveryRequired);
            }
            result => result?,
        };
        for (_, text) in &inputs {
            stored
                .messages
                .push(Message::plain(Role::User, text.clone()));
        }
        let mut request = make_request_mode(
            &stored.config,
            &invocation,
            stored.messages.clone(),
            stored.user_questions,
            stored.creation.is_some(),
            stored.editing.is_some(),
            MemoryToolSelection {
                bindings: &stored.memories,
                version: stored.memory_read_version,
            },
        );
        if stored.skill.is_some()
            || stored.derived
            || stored.quoted_paths.is_some()
            || view_revision.is_some_and(|v| v > 0)
        {
            request.tools = catalog
                .definitions()
                .map_err(|_| EngineError::RecoveryRequired)?;
        }
        if let (Some(source), Some(path)) = (&quote, &stored.verbatim_read_path) {
            verbatim::prepare(&mut request, path, source)?;
        }
        if let Some(sources) = &set {
            quoted::prepare(&mut request, sources)?;
        }
        let correction = if let Some(source) = quote.as_deref().or(ordered_text.as_deref()) {
            let missed:bool=self.connection.query_row("SELECT EXISTS(SELECT 1 FROM events WHERE run_id=? AND kind='model.quotation_mismatch')",[run],|r|r.get(0))?;
            missed.then_some(source)
        } else {
            None
        };
        if request.validate().is_err() {
            self.stop_agent(run, "limited", "context_budget")?;
            return self.agent_view(owner, run);
        }
        let epoch: i64 = self.connection.query_row(
            "SELECT epoch FROM runtime_host WHERE singleton=1",
            [],
            |r| r.get(0),
        )?;
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        if pause::held(&tx, run)? {
            drop(tx);
            return self.agent_view(owner, run);
        }
        if let Some(pinned) = view_revision
            && pinned != tool_views::revision(&tx, run)?
        {
            drop(tx);
            return self.agent_view(owner, run);
        }
        tx.execute("INSERT INTO runtime_invocations(invocation,run_id,ordinal,request,request_digest,state,epoch,fencing,attempt) VALUES(?,?,?,?,?,'dispatched',?,?,1)",params![invocation,run,stored.invocations+1,encode(&request)?,digest("model-request-v1",&request)?,epoch,stored.invocations+1])?;
        if let Some(pinned) = view_revision {
            tx.execute(
                "INSERT INTO agent_tool_view_snapshots VALUES(?,?,?)",
                params![invocation, run, pinned],
            )?;
        }
        contracts::capture(&tx, &invocation, &request, &catalog)?;
        tx.execute("UPDATE runtime_runs SET phase='model_pending',active_invocation=?,invocations=invocations+1,steps=steps+1 WHERE run_id=? AND phase='ready'",params![invocation,run])?;
        if !inputs.is_empty() {
            tx.execute(
                "UPDATE runtime_runs SET messages=? WHERE run_id=?",
                params![encode(&stored.messages)?, run],
            )?;
            input_queue::consume(&tx, run, &invocation, &inputs)?;
        }
        host_protocol::model_event(&tx, run, &invocation, "model.dispatched")?;
        if correction.is_some() {
            tx.execute(
                "INSERT INTO events(run_id,kind) VALUES(?,'model.quotation_retry_dispatched')",
                [run],
            )?;
        }
        tx.commit()?;
        let remaining = stored
            .config
            .deadline_unix
            .saturating_sub(now()?)
            .clamp(0, 120) as u64;
        let (adapter_sender, adapter_cancellation) = watch::channel(*cancellation.borrow());
        let adapter_signal = ModelCallCancellation(adapter_sender);
        let started = tokio::time::Instant::now();
        let wait_limit = Duration::from_secs(remaining);
        let observation = |kind, adapter_issue| {
            Some(model_observation::DispatchObservation {
                kind,
                adapter_issue,
                invocation: &invocation,
                started,
                wait_limit,
            })
        };
        let result = tokio::select! {
            _=async{let _=cancellation.changed().await;adapter_signal.0.send_replace(true);}=>{return self.cancel_agent(owner,run,grant);}
            _=async{memory::wait_authority_revoked(authority).await;adapter_signal.0.send_replace(true);}=>{if authority.read.is_revoked(){return self.cancel_agent(owner,run,grant);}self.stop_agent(run,"recovery_required","memory_permission_revoked")?;return self.agent_view(owner,run);}
            result=tokio::time::timeout(wait_limit,if let Some(text)=correction{gateway.generate_verbatim_retry(&request,adapter_cancellation,text)}else{gateway.generate_observed(&request,adapter_cancellation)})=>result,
        };
        if *cancellation.borrow() || grant.is_revoked() {
            return self.cancel_agent(owner, run, grant);
        }
        if now()? >= stored.config.deadline_unix {
            self.stop_agent_observed(
                run,
                "recovery_required",
                "model_deadline",
                observation("run_deadline", None),
            )?;
            return self.agent_view(owner, run);
        }
        match result {
            Ok(Ok(candidate)) => {
                let _response_sources = match self
                    .revalidate_sources_authority(&stored.config, authority)
                    .await
                {
                    Ok(v) => v,
                    Err(_) => {
                        self.stop_agent(run, "recovery_required", "source_changed_during_model")?;
                        return self.agent_view(owner, run);
                    }
                };
                if now()? >= stored.config.deadline_unix {
                    self.stop_agent(run, "limited", "deadline")?;
                    return self.agent_view(owner, run);
                }
                if let Err(error) =
                    self.accept_candidate(&stored, &invocation, epoch, &candidate, authority)
                {
                    self.stop_agent(run, "recovery_required", "invalid_model_response")?;
                    return Err(error);
                }
            }
            Ok(Err(issue)) => self.stop_agent_observed(
                run,
                "recovery_required",
                "model_unknown",
                observation("gateway_failed", Some(issue)),
            )?,
            Err(_) => self.stop_agent_observed(
                run,
                "recovery_required",
                "model_unknown",
                observation("call_time_limit", None),
            )?,
        }
        if stored.skill.is_some() || stored.derived || stored.quoted_paths.is_some() {
            self.agent_view_authorized(owner, run, grant).await
        } else {
            self.agent_view(owner, run)
        }
    }
    fn accept_candidate(
        &mut self,
        stored: &StoredRun,
        invocation: &str,
        epoch: i64,
        candidate: &ResponseCandidate,
        authority: creation::Authority<'_>,
    ) -> Result<(), EngineError> {
        let grant = authority.read;
        check_grant(&stored.config, grant)?;
        self.check_memory_bindings(stored, authority.memories)?;
        self.revalidate_memory_sources(&stored.config, authority.memories)?;
        self.check_creation_binding(stored, grant, authority.create)?;
        self.check_edit_binding(stored, grant, authority.edit)?;
        if !valid_id(&candidate.response_id)
            || candidate.tool_calls.len() > 80
            || encode(candidate)?.len() > 256 * 1024
            || (candidate.tool_calls.is_empty() && candidate.finish_reason != "stop")
            || (!candidate.tool_calls.is_empty() && candidate.finish_reason != "tool_calls")
            || candidate.native_usage.as_ref().is_some_and(|usage| {
                usage.output_tokens > u64::from(stored.config.max_output_tokens)
            })
        {
            return Err(EngineError::Invalid);
        }
        let catalog = self.invocation_catalog(&stored.config, invocation)?;
        let mut ids = std::collections::BTreeSet::new();
        let mut requests = Vec::new();
        let mut question = None;
        let mut quoted_proposals = std::collections::BTreeSet::new();
        for call in &candidate.tool_calls {
            if !valid_id(&call.id)
                || !ids.insert(&call.id)
                || stored
                    .messages
                    .iter()
                    .flat_map(|m| &m.tool_calls)
                    .any(|old| old.id == call.id)
            {
                return Err(EngineError::Invalid);
            }
            let pin = catalog
                .pin(&call.name)
                .map_err(|_| EngineError::Forbidden)?;
            catalog
                .validate_input(&pin, &call.arguments)
                .map_err(|_| EngineError::Invalid)?;
            if call.name == "ask_user" {
                if !stored.user_questions || candidate.tool_calls.len() != 1 {
                    return Err(EngineError::Invalid);
                }
                question = Some(
                    orange_protocol::questions::AskUser::parse(&call.arguments)
                        .ok_or(EngineError::Invalid)?,
                );
            } else {
                let request = AgentRequest::parse(&call.name, &call.arguments)?;
                if let Some(paths) = &stored.quoted_paths {
                    quoted::check_proposal(
                        &self.connection,
                        &stored.config.run_id,
                        paths,
                        &request,
                        &mut quoted_proposals,
                    )?;
                }
                if matches!(
                    request,
                    AgentRequest::Workspace(WorkspaceRequest::WriteFile(_))
                ) && stored.creation.is_none()
                {
                    return Err(EngineError::Forbidden);
                }
                if matches!(
                    request,
                    AgentRequest::Workspace(WorkspaceRequest::ApplyPatch(_))
                ) && stored.editing.is_none()
                {
                    return Err(EngineError::Forbidden);
                }
                if let AgentRequest::Memory(memory) = &request {
                    let binding = stored
                        .memories
                        .iter()
                        .find(|v| v.scope_id == memory.scope())
                        .ok_or(EngineError::Forbidden)?;
                    if matches!(memory, crate::memory::tools::MemoryRequest::MemoryWrite(_))
                        && !binding.write
                    {
                        return Err(EngineError::Forbidden);
                    }
                }
                requests.push(request);
            }
        }
        let c = &stored.config;
        let mut messages = stored.messages.clone();
        messages.push(Message {
            role: Role::Assistant,
            content: candidate.text.clone(),
            tool_calls: candidate.tool_calls.clone(),
            tool_call_id: None,
        });
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let valid:bool=tx.query_row("SELECT EXISTS(SELECT 1 FROM runtime_invocations i JOIN runs r USING(run_id) JOIN runtime_runs rr USING(run_id) JOIN runtime_host h ON h.singleton=1 WHERE i.invocation=? AND i.run_id=? AND i.state='dispatched' AND i.epoch=? AND h.epoch=i.epoch AND i.attempt=1 AND r.active=1 AND rr.active_invocation=i.invocation AND rr.phase='model_pending')",params![invocation,c.run_id,epoch],|r|r.get(0))?;
        if !valid {
            return Err(EngineError::RecoveryRequired);
        }
        tx.execute(
            "INSERT INTO responses(invocation,run_id,attempt,digest,body) VALUES(?,?,1,?,?)",
            params![
                invocation,
                c.run_id,
                digest("model-response-v1", candidate)?,
                encode(candidate)?
            ],
        )?;
        if let Some(args) = &question {
            questions::commit_question(&tx, c, invocation, &candidate.tool_calls[0].id, args)?;
        }
        for (ordinal, (call, request)) in candidate.tool_calls.iter().zip(requests).enumerate() {
            if let AgentRequest::Workspace(WorkspaceRequest::ApplyPatch(args)) = &request
                && stored
                    .skill
                    .as_ref()
                    .is_some_and(|s| s.template.requires_edit_grant())
                && !crate::skills::source_references(&tx, &c.run_id)?
                    .iter()
                    .any(|r| r.path == args.path && r.sha256 == args.expected_sha256)
            {
                return Err(EngineError::Forbidden);
            }
            let ordinal = i64::try_from(ordinal).map_err(|_| EngineError::Invalid)?;
            let id = format!("op-{}", uuid::Uuid::new_v4());
            let environment = if let AgentRequest::Memory(memory) = &request {
                stored
                    .memories
                    .iter()
                    .find(|v| v.scope_id == memory.scope())
                    .ok_or(EngineError::Forbidden)?
                    .environment
                    .as_str()
            } else if matches!(
                request,
                AgentRequest::Workspace(WorkspaceRequest::WriteFile(_))
            ) {
                stored
                    .creation
                    .as_ref()
                    .ok_or(EngineError::Forbidden)?
                    .environment
                    .as_str()
            } else if matches!(
                request,
                AgentRequest::Workspace(WorkspaceRequest::ApplyPatch(_))
            ) {
                stored
                    .editing
                    .as_ref()
                    .ok_or(EngineError::Forbidden)?
                    .environment
                    .as_str()
            } else {
                c.environment.as_str()
            };
            tx.execute("INSERT INTO operations(operation_id,owner,run_id,invocation,argument_digest,tool_version,environment,policy,requires_approval,state,request_json,call_id,ordinal) VALUES(?,?,?,?,?,?,?,?,1,'intended',?,?,?)",params![id,c.owner,c.run_id,invocation,request.digest()?,request.version(),environment,c.policy,encode(&request)?,call.id,ordinal])?;
            if let AgentRequest::Memory(memory) = &request {
                let entry = match memory {
                    crate::memory::tools::MemoryRequest::MemoryRead(v) => v.entry_id.clone(),
                    crate::memory::tools::MemoryRequest::MemoryReadV2(v) => v
                        .entry()
                        .map(|v| v.entry_id)
                        .unwrap_or_else(|| uuid::Uuid::new_v4().to_string()),
                    crate::memory::tools::MemoryRequest::MemoryWrite(v) => v
                        .entry_id
                        .clone()
                        .unwrap_or_else(|| uuid::Uuid::new_v4().to_string()),
                };
                tx.execute("INSERT INTO runtime_memory_operations(operation_id,scope_id,entry_id) VALUES(?,?,?)",params![id,memory.scope(),entry])?;
            }
            tx.execute(
                "INSERT INTO events(run_id,operation_id,kind) VALUES(?,?,'operation.intended')",
                params![c.run_id, id],
            )?;
        }
        let done = candidate.tool_calls.is_empty();
        let awaiting_input = done
            && tx.query_row(
                "SELECT EXISTS(SELECT 1 FROM agent_run_inputs WHERE run_id=? AND state='queued')",
                [&c.run_id],
                |r| r.get::<_, bool>(0),
            )?;
        let missing_source = done
            && stored
                .skill
                .as_ref()
                .is_some_and(|s| s.template.requires_sources())
            && crate::skills::source_references(&tx, &c.run_id)?.is_empty();
        let expected = if done && stored.verbatim_read_path.is_some() {
            verbatim::source(&tx, &c.run_id, stored.verbatim_read_path.as_deref())?
        } else {
            None
        };
        let set = if done {
            quoted::evidence(&tx, &c.run_id, stored.quoted_paths.as_deref())?
        } else {
            None
        };
        let quote_missing = done
            && ((stored.verbatim_read_path.is_some() && expected.is_none())
                || (stored.quoted_paths.is_some() && set.is_none()));
        let misquoted = expected
            .as_ref()
            .is_some_and(|source| !verbatim::contains_quote(&candidate.text, source))
            || set
                .as_ref()
                .is_some_and(|sources| candidate.text != quoted::answer(sources));
        let mut retry_exhausted = false;
        if misquoted {
            if let Some(source) = expected.as_ref() {
                messages.push(Message::plain(
                    Role::User,
                    verbatim::correction(&candidate.text, source),
                ));
            } else {
                retry_exhausted=tx.query_row("SELECT EXISTS(SELECT 1 FROM events WHERE run_id=? AND kind='model.quotation_retry_dispatched')",[&c.run_id],|r|r.get(0))?;
                if !retry_exhausted {
                    messages.push(Message::plain(
                        Role::User,
                        quoted::ANSWER_INSTRUCTION.into(),
                    ));
                }
            }
            tx.execute(
                "INSERT INTO events(run_id,kind) VALUES(?,'model.quotation_mismatch')",
                [&c.run_id],
            )?;
        }
        let missing_patch = done && stored.skill.as_ref().is_some_and(|s|s.template.requires_edit_grant())
            && !tx.query_row("SELECT EXISTS(SELECT 1 FROM operations WHERE run_id=? AND state='succeeded' AND context_applied=1 AND json_extract(request_json,'$.tool')='apply_patch')", [&c.run_id], |r|r.get::<_,bool>(0))?;
        tx.execute(
            "UPDATE runtime_invocations SET state='committed' WHERE invocation=?",
            [invocation],
        )?;
        tx.execute(
            "UPDATE runtime_runs SET messages=?,phase=?,final_text=?,failure=?,active_invocation=CASE WHEN ? THEN NULL ELSE active_invocation END WHERE run_id=?",
            params![
                encode(&messages)?,
                if missing_source || missing_patch || quote_missing || retry_exhausted {
                    "failed"
                } else if misquoted || awaiting_input {
                    "ready"
                } else if done {
                    "completed"
                } else if question.is_some() {
                    "awaiting_user"
                } else {
                    "tools_pending"
                },
                if done && !awaiting_input && !missing_source && !missing_patch && !quote_missing && !misquoted {
                    Some(&candidate.text)
                } else {
                    None
                },
                if retry_exhausted {Some("ordered_quotation_mismatch")} else if quote_missing {
                    Some("complete_verbatim_read_required")
                } else if missing_patch {
                    Some("skill_patch_required")
                } else {
                    missing_source.then_some("skill_source_required")
                },
                misquoted || awaiting_input,
                c.run_id
            ],
        )?;
        if let Some(sources) = &set
            && !misquoted
            && !awaiting_input
        {
            quoted::save_receipt(&tx, &c.run_id, invocation, &candidate.text, sources)?;
        }
        host_protocol::model_event(&tx, &c.run_id, invocation, "model.committed")?;
        crate::memory::check_execution_grants(
            &tx,
            authority.memories,
            &c.owner,
            &c.policy,
            &self.memory_session,
        )
        .map_err(memory::error)?;
        tx.commit()?;
        Ok(())
    }
    async fn advance_tool(
        &mut self,
        stored: StoredRun,
        authority: creation::Authority<'_>,
        mut cancellation: watch::Receiver<bool>,
    ) -> Result<(), EngineError> {
        let grant = authority.read;
        let c = &stored.config;
        let operations = self.pending_operations(&c.run_id)?;
        let Some(op) = operations.first() else {
            return Err(EngineError::Invalid);
        };
        if matches!(op.state.as_str(), "unknown" | "dispatching") {
            self.stop_agent(&c.run_id, "recovery_required", "interrupted_tool")?;
            grant.request_revoke();
            return Ok(());
        }
        if matches!(op.state.as_str(), "succeeded" | "failed") {
            return self.apply_tool_context(&stored, op);
        }
        if stored.steps >= forks::effective_limits(&self.connection, c)?.0 {
            self.stop_agent(&c.run_id, "limited", "execution_budget")?;
            return Ok(());
        }
        let (_, pin) = self.intent_contract(c, op)?;
        self.require_tool_approval_pin(op, &pin)?;
        if matches!(op.request, AgentRequest::Memory(_)) {
            return self
                .advance_memory_tool(&stored, op, authority, cancellation)
                .await;
        }
        if let AgentRequest::Workspace(WorkspaceRequest::WriteFile(args)) = &op.request {
            return self
                .advance_creation_tool(&stored, op, args.clone(), authority, cancellation)
                .await;
        }
        if matches!(
            op.request,
            AgentRequest::Workspace(WorkspaceRequest::ApplyPatch(_))
        ) {
            return self
                .advance_edit_tool(&stored, op, authority, cancellation)
                .await;
        }
        // Capacity acquisition may wait, but has no filesystem effect before claim.
        let prepared = tokio::select! {
            _=cancellation.changed()=>{self.cancel_agent(&c.owner,&c.run_id,grant)?;return Ok(());}
            result=grant.prepare(&c.owner,&c.environment,&c.policy,op.request.workspace()?.clone())=>result?,
        };
        if *cancellation.borrow() || !prepared.is_authorized() {
            self.cancel_agent(&c.owner, &c.run_id, grant)?;
            return Ok(());
        }
        if now()? >= c.deadline_unix {
            self.stop_agent(&c.run_id, "limited", "deadline")?;
            return Ok(());
        }
        match self.claim_with_runtime_step(&op.operation(c), now()?, true) {
            Err(JournalError::Paused) => return Ok(()),
            Err(JournalError::Revoked) if now()? >= c.deadline_unix => {
                self.stop_agent(&c.run_id, "limited", "deadline")?;
                return Ok(());
            }
            Err(JournalError::ApprovalRequired) => return Err(EngineError::ApprovalRequired),
            other => other?,
        }
        let result = tokio::select! {
            _=cancellation.changed()=>{self.cancel_agent(&c.owner,&c.run_id,grant)?;return Ok(());}
            result=prepared.execute()=>result,
        };
        if *cancellation.borrow() || grant.is_revoked() {
            self.cancel_agent(&c.owner, &c.run_id, grant)?;
            return Ok(());
        }
        match result {
            Ok(receipt) => {
                self.validate_tool_output(
                    c,
                    op,
                    &serde_json::to_value(receipt.result()).map_err(|_| EngineError::Invalid)?,
                    crate::catalog::OutputChannel::Durable,
                )?;
                self.validate_tool_output(
                    c,
                    op,
                    &serde_json::from_str(receipt.model_text())
                        .map_err(|_| EngineError::Invalid)?,
                    crate::catalog::OutputChannel::Model,
                )?;
                let tx = self
                    .connection
                    .transaction_with_behavior(TransactionBehavior::Immediate)?;
                if tx.execute("UPDATE operations SET state='succeeded',result_digest=?,result_json=?,model_result=? WHERE operation_id=? AND state='dispatching'",params![digest("tool-result-v1",receipt.result())?,encode(receipt.result())?,receipt.model_text(),op.id])?!=1{return Err(EngineError::RecoveryRequired);}
                tx.execute("INSERT INTO events(run_id,operation_id,kind) VALUES(?,?,'operation.succeeded')",params![c.run_id,op.id])?;
                tx.commit()?;
                // Receipt keeps the authorization lease until this commit is durable.
            }
            Err(WorkspaceError::Timeout | WorkspaceError::Interrupted) => {
                self.stop_agent(&c.run_id, "recovery_required", "tool_unknown")?
            }
            Err(error) => {
                let code = tool_error_code(&error);
                self.validate_tool_output(
                    c,
                    op,
                    &serde_json::json!({"error":code}),
                    crate::catalog::OutputChannel::Model,
                )?;
                let tx = self
                    .connection
                    .transaction_with_behavior(TransactionBehavior::Immediate)?;
                tx.execute("UPDATE operations SET state='failed',error_code=?,model_result=? WHERE operation_id=? AND state='dispatching'",params![code,encode(&serde_json::json!({"error":code}))?,op.id])?;
                tx.execute(
                    "INSERT INTO events(run_id,operation_id,kind) VALUES(?,?,'operation.failed')",
                    params![c.run_id, op.id],
                )?;
                tx.commit()?;
            }
        }
        // Context is a separate recoverable transaction. No repeated tool effect.
        if let Some(updated) = self
            .pending_operations(&c.run_id)?
            .first()
            .filter(|o| matches!(o.state.as_str(), "succeeded" | "failed"))
        {
            self.apply_tool_context(&stored, updated)?;
        }
        Ok(())
    }
    fn apply_tool_context(
        &mut self,
        stored: &StoredRun,
        op: &StoredOperation,
    ) -> Result<(), EngineError> {
        if stored.active.as_deref() != Some(&op.invocation) {
            return Err(EngineError::Invalid);
        }
        self.checked_cached_result(&stored.config, op)?;
        let mut messages = stored.messages.clone();
        messages.push(Message {
            role: Role::Tool,
            content: op.model_result.clone().ok_or(EngineError::Invalid)?,
            tool_calls: vec![],
            tool_call_id: Some(op.call_id.clone()),
        });
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        if tx.execute("UPDATE operations SET context_applied=1 WHERE operation_id=? AND context_applied=0 AND state IN('succeeded','failed')",[&op.id])?!=1{return Err(EngineError::RecoveryRequired);}
        let remaining: i64 = tx.query_row(
            "SELECT count(*) FROM operations WHERE invocation=? AND context_applied=0",
            [&op.invocation],
            |r| r.get(0),
        )?;
        tx.execute(
            "UPDATE runtime_runs SET messages=?,phase=? WHERE run_id=?",
            params![
                encode(&messages)?,
                if remaining == 0 {
                    "ready"
                } else {
                    "tools_pending"
                },
                stored.config.run_id
            ],
        )?;
        tx.commit()?;
        Ok(())
    }
    async fn revalidate_sources_authority(
        &self,
        c: &RunConfig,
        authority: creation::Authority<'_>,
    ) -> Result<memory::SourceProof, EngineError> {
        if let Some(run) = derived::parent_for_read(&self.connection, &c.owner, &c.run_id)? {
            self.check_registered_run_root(c, authority.read)?;
            let parent = self.agent_config(&c.owner, &run)?;
            return self.revalidate_own_sources(&parent, authority).await;
        }
        self.revalidate_own_sources(c, authority).await
    }
    async fn revalidate_own_sources(
        &self,
        c: &RunConfig,
        authority: AgentAuthority<'_>,
    ) -> Result<memory::SourceProof, EngineError> {
        let grant = authority.read;
        let memories = authority.memories;
        self.check_registered_run_root(c, grant)?;
        self.revalidate_memory_sources(c, memories)?;
        let mut proof = self.verify_run_memory_provenance(c, authority).await?;
        proof.cover(authority)?;
        proof.retain_host(self);
        let rows = {
            let mut statement=self.connection.prepare("SELECT request_json,result_digest,result_json,operation_id FROM operations WHERE run_id=? AND state='succeeded' AND request_json IS NOT NULL")?;
            statement
                .query_map([&c.run_id], |r| {
                    Ok((
                        r.get::<_, String>(0)?,
                        r.get::<_, String>(1)?,
                        r.get::<_, String>(2)?,
                        r.get::<_, String>(3)?,
                    ))
                })?
                .collect::<Result<Vec<_>, _>>()?
        };
        let mut leases = Vec::new();
        for (request, expected, encoded, id) in rows {
            let op = self.operation_record(c, &id)?;
            self.intent_contract(c, &op)?;
            self.checked_cached_result(c, &op)?;
            if matches!(op.request, AgentRequest::Memory(_)) {
                continue;
            }
            if self.editing_binding(&c.run_id)?.is_some() {
                #[cfg(target_vendor = "apple")]
                {
                    let access = self.edit_history_access(c, grant, &op)?;
                    leases.push(
                        self.revalidate_agent_history(access, grant)
                            .await
                            .map_err(editing::error)?,
                    );
                    continue;
                }
                #[cfg(not(target_vendor = "apple"))]
                return Err(EngineError::Forbidden);
            }
            let request: AgentRequest =
                serde_json::from_str(&request).map_err(|_| EngineError::Invalid)?;
            if let AgentRequest::Workspace(WorkspaceRequest::WriteFile(args)) = &request {
                leases.push(
                    self.creation_source_lease(c, grant, args, &encoded, &expected)
                        .await?,
                );
                continue;
            }
            let receipt = grant
                .execute(
                    &c.owner,
                    &c.environment,
                    &c.policy,
                    request.workspace()?.clone(),
                )
                .await?;
            if digest("tool-result-v1", receipt.result())? != expected {
                return Err(WorkspaceError::VersionChanged.into());
            }
            leases.push(receipt);
        }
        proof.files.extend(
            leases
                .into_iter()
                .map(workspace::ToolReceipt::into_authority_lease),
        );
        proof.check(self)?;
        Ok(proof)
    }
}
struct MemoryToolSelection<'a> {
    bindings: &'a [crate::memory::MemoryCapability],
    version: u8,
}
fn make_request_mode(
    c: &RunConfig,
    invocation: &str,
    messages: Vec<Message>,
    user_questions: bool,
    create_files: bool,
    edit_files: bool,
    memory: MemoryToolSelection<'_>,
) -> GenerateRequest {
    let mut tools = workspace::definitions();
    if user_questions {
        tools.push(orange_protocol::questions::definition());
    }
    if create_files {
        tools.push(workspace::creation::definition());
    }
    if edit_files {
        tools.push(workspace::patch::definition());
    }
    if !memory.bindings.is_empty() {
        let specs = if memory.version == 2 {
            crate::memory::tools::discovery_scoped_specs(memory.bindings)
        } else {
            crate::memory::tools::scoped_specs(memory.bindings)
        };
        tools.extend(
            specs
                .into_iter()
                .map(|v| orange_protocol::model::ToolDefinition {
                    name: v.name,
                    description: v.description,
                    parameters: v.input_schema,
                }),
        );
    }
    GenerateRequest {
        invocation_id: invocation.into(),
        model_version: c.model_version.clone(),
        messages,
        tools,
        max_output_tokens: c.max_output_tokens,
    }
}
fn check_grant(c: &RunConfig, grant: &WorkspaceGrant) -> Result<(), EngineError> {
    if grant.is_revoked()
        || grant.owner() != c.owner
        || grant.environment() != c.environment
        || grant.policy() != c.policy
    {
        return Err(EngineError::Forbidden);
    }
    Ok(())
}
fn tool_error_code(error: &WorkspaceError) -> &'static str {
    match error {
        WorkspaceError::Invalid => "invalid_arguments",
        WorkspaceError::Forbidden => "forbidden",
        WorkspaceError::Revoked => "revoked",
        WorkspaceError::EnvironmentChanged => "environment_changed",
        WorkspaceError::PersistentIdentityUnavailable => "persistent_identity_unavailable",
        WorkspaceError::Limit | WorkspaceError::FileTooLarge => "limit",
        WorkspaceError::VersionChanged => "version_changed",
        WorkspaceError::SnapshotChanged => "snapshot_changed",
        WorkspaceError::NotText => "not_text",
        WorkspaceError::Io(_) => "filesystem_error",
        WorkspaceError::Interrupted | WorkspaceError::Timeout => "unknown",
    }
}

#[cfg(test)]
mod tests;
