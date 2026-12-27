//! Durable progress for one reviewed, bounded repair. The journal contains
//! instructions, hashes and proposed expressions, never approvals or source
//! snapshots. Every operation reopens the live desk and its pinned inputs.
use super::*;
use crate::api::checks::{
    CodexRepairChoice as Choice, CodexRepairCommand as Command, CodexRepairPlan as View,
    CodexRepairStep as Step,
};
use crate::host::studio::references;
use serde::{Deserialize, Serialize};

pub(super) mod agent;
mod block;
pub(crate) mod device;

const MAX: usize = 6;
const RETRIES: u32 = 2;

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Item {
    path_hash: String,
    line_hash: String,
    goal: String,
    attempts: u32,
    phase: Phase,
}
#[derive(Serialize, Deserialize)]
enum Phase {
    Ready,
    // Durable before dispatch. A crash or an ambiguous result cannot
    // automatically schedule another call on the user's behalf.
    Unconfirmed,
    Invalid,
    Proposed(String),
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Batch {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    device: Option<device::Binding>,
    binding: String,
    model: String,
    steps: Vec<Item>,
}

fn db(root: &Path) -> Result<Connection> {
    let db = personal_jobs::open(root)?;
    db.execute_batch(
        "PRAGMA foreign_keys=ON; PRAGMA synchronous=FULL;
        CREATE TABLE IF NOT EXISTS codex_repairs_v1(
            project TEXT PRIMARY KEY REFERENCES studio_projects_v1(id) ON DELETE CASCADE,
            workspace TEXT NOT NULL, revision TEXT NOT NULL,
            body TEXT NOT NULL CHECK(length(CAST(body AS BLOB))<=32768)
        ) WITHOUT ROWID;",
    )
    .map_err(storage)?;
    Ok(db)
}
pub(crate) fn forget(root: &Path, workspace: &str) -> Result<()> {
    let conn = personal_jobs::open(root)?;
    let exists:bool=conn.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_schema WHERE type='table' AND name='codex_repairs_v1')",[],|r| r.get(0)).map_err(storage)?;
    if exists {
        conn.execute(
            "DELETE FROM codex_repairs_v1 WHERE workspace=?",
            [workspace],
        )
        .map_err(storage)?;
    }
    Ok(())
}

fn read(conn: &Connection, ctx: &Query) -> Result<Option<(String, Batch)>> {
    stored(conn, &ctx.project, &ctx.scope.workspace_id)
}

fn stored(conn: &Connection, project: &str, workspace: &str) -> Result<Option<(String, Batch)>> {
    let saved: Option<(String, String)> = conn
        .query_row(
            "SELECT revision,body FROM codex_repairs_v1 WHERE project=? AND workspace=?",
            params![project, workspace],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()
        .map_err(storage)?;
    saved
        .map(|(rev, body)| Ok((rev, serde_json::from_str(&body).map_err(storage)?)))
        .transpose()
}

pub(crate) fn progress(
    conn: &Connection,
    project: &str,
    workspace: &str,
) -> Result<Option<crate::api::studio::RepairProgress>> {
    let Some((revision, batch)) = stored(conn, project, workspace)? else {
        return Ok(None);
    };
    batch.validate()?;
    Ok(Some(crate::api::studio::RepairProgress {
        revision,
        used: batch.used(),
        budget: batch.budget(),
        total: batch.steps.len() as u32,
        completed: batch
            .steps
            .iter()
            .filter(|s| matches!(s.phase, Phase::Proposed(_)))
            .count() as u32,
        uncertain: batch
            .steps
            .iter()
            .any(|s| matches!(s.phase, Phase::Unconfirmed)),
    }))
}

fn save(conn: &Connection, ctx: &Query, prior: &str, batch: &Batch) -> Result<String> {
    let rev = Uuid::new_v4().to_string();
    let json = serde_json::to_string(batch).map_err(storage)?;
    let count = if prior.is_empty() {
        conn.execute("INSERT OR IGNORE INTO codex_repairs_v1(project,workspace,revision,body) VALUES(?,?,?,?)",
            params![ctx.project, ctx.scope.workspace_id, rev, json])
    } else {
        conn.execute("UPDATE codex_repairs_v1 SET revision=?,body=? WHERE project=? AND workspace=? AND revision=?",
            params![rev, json, ctx.project, ctx.scope.workspace_id, prior])
    }.map_err(storage)?;
    ensure_one(count)?;
    Ok(rev)
}

fn goal_valid(goal: &str) -> bool {
    !goal.is_empty()
        && goal == goal.trim()
        && goal.len() <= 240
        && safe_text(goal)
        && !sensitive(goal)
}

fn original_valid(line: &str) -> bool {
    if line.len() <= 256 && block::parse(line).is_some() {
        return true;
    }
    let Some((left, right)) = line.split_once("=>") else {
        return false;
    };
    safe_text(line)
        && !sensitive(line)
        && eligible(line)
        && line == line.trim()
        && line.len() <= 128
        && left.contains('(')
        && left.trim_end().ends_with(')')
        && right.ends_with(';')
        && right.matches(';').count() == 1
        && !line.contains('`')
}

pub(crate) fn return_targets(excerpt: &str) -> Vec<String> {
    if excerpt.len() > 3000 {
        return vec![];
    }
    block::targets(excerpt)
        .into_iter()
        .map(str::to_owned)
        .collect()
}

fn declarations(body: &str) -> impl Iterator<Item = &str> {
    body.split_inclusive('\n')
        .scan(0usize, |offset, row| {
            let end = *offset + row.trim_end().len();
            *offset += row.len();
            (end <= 1800).then_some(row.trim())
        })
        .filter(|s| s.contains("=>") && original_valid(s))
        .chain(block::targets(body))
}

fn suffix(before: &str, output: &str) -> Option<String> {
    let line = output.trim();
    let canonical = block::canonical(before);
    let prefix = &canonical[..canonical.find("=>")? + 2];
    let expression = line.strip_prefix(prefix)?;
    let body = expression.strip_suffix(';')?;
    if line == canonical.as_ref()
        || line.len() > 512
        || !safe_text(line)
        || sensitive(line)
        || body.trim().is_empty()
        || body.contains(';')
        || body.contains("//")
        || body.contains("/*")
        || body.contains('`')
    {
        return None;
    }
    if let Some(block) = block::parse(before) {
        let candidate = block.replace(expression)?;
        block::parse(&candidate)?;
    }
    Some(expression.to_owned())
}

impl Batch {
    fn new(binding: String, model: String, choices: &[Choice], files: &Files) -> Result<Self> {
        if !(1..=MAX).contains(&choices.len()) {
            return Err(invalid());
        }
        let mut steps = Vec::new();
        let mut seen = BTreeSet::new();
        for c in choices {
            let file = files.get(&c.path).ok_or_else(stale)?;
            if !scope::editable(&c.path)
                || !seen.insert(&c.path)
                || !goal_valid(&c.goal)
                || !original_valid(&c.before)
                || file.len() > project_schema::FILE_LIMIT
                || digest(file) != c.sha256
                || file.find(&c.before) != file.rfind(&c.before)
                || !declarations(file).any(|line| line == c.before)
                || !file[..file.floor_char_boundary(1800)].contains(&c.before)
            {
                return Err(invalid());
            }
            steps.push(Item {
                path_hash: digest(&c.path),
                line_hash: digest(&c.before),
                goal: c.goal.clone(),
                attempts: 0,
                phase: Phase::Ready,
            });
        }
        Ok(Self {
            device: None,
            binding,
            model,
            steps,
        })
    }

    fn budget(&self) -> u32 {
        self.steps.len() as u32 + RETRIES
    }
    fn used(&self) -> u32 {
        self.steps.iter().map(|s| s.attempts).sum()
    }
    // Unstarted steps retain their first call. Two additional attempts
    // are shared by the entire plan, even after a restart.
    fn committed(&self) -> u32 {
        self.steps.iter().map(|s| s.attempts.max(1)).sum()
    }
    fn validate(&self) -> Result<()> {
        if let Some(target) = &self.device {
            target.validate(&self.steps)?;
        }
        if !(1..=MAX).contains(&self.steps.len())
            || self.steps.iter().any(|i| {
                i.attempts > 2
                    || !goal_valid(&i.goal)
                    || (i.attempts == 0) != matches!(i.phase, Phase::Ready)
            })
            || self.committed() > self.budget()
        {
            return Err(stale());
        }
        Ok(())
    }
    fn reserve(
        &mut self,
        index: usize,
        action: &str,
        change: Option<&Choice>,
        unresolved: bool,
    ) -> Result<()> {
        self.validate()?;
        if self.device.as_ref().is_some_and(|d| d.pending.is_some()) {
            return Err(failure("REPAIR_PENDING"));
        }
        if self.used() >= self.budget() || (action != "step" && self.committed() >= self.budget()) {
            return Err(failure("PROJECT_GOAL_BUDGET"));
        }
        let first = self
            .steps
            .iter()
            .position(|i| !matches!(i.phase, Phase::Proposed(_)));
        let step = self.steps.get_mut(index).ok_or_else(invalid)?;
        if step.attempts >= 2 {
            return Err(failure("PROJECT_GOAL_BUDGET"));
        }
        match (action, &step.phase, change) {
            ("step", Phase::Ready, None) if first == Some(index) => {}
            ("retry", Phase::Unconfirmed | Phase::Invalid, None) if first == Some(index) => {}
            ("feedback", Phase::Proposed(_), None) if unresolved && first.is_none() => {}
            ("revise", Phase::Proposed(_), Some(c))
                if unresolved
                    && first.is_none()
                    && goal_valid(&c.goal)
                    && c.goal != step.goal
                    && digest(&c.path) == step.path_hash
                    && digest(&c.before) == step.line_hash =>
            {
                step.goal = c.goal.clone()
            }
            _ => return Err(stale()),
        }
        step.attempts += 1;
        step.phase = Phase::Unconfirmed;
        Ok(())
    }
    fn view(&self, rev: String, files: &Files, draft: bool) -> Result<View> {
        self.validate()?;
        let mut steps = Vec::new();
        let mut edits = Vec::new();
        let mut seen = BTreeSet::new();
        for i in &self.steps {
            let (path, body) = files
                .iter()
                .find(|(p, _)| digest(p) == i.path_hash)
                .ok_or_else(stale)?;
            if !scope::editable(path)
                || !seen.insert(path)
                || body.len() > project_schema::FILE_LIMIT
            {
                return Err(stale());
            }
            let before = declarations(body)
                .find(|v| digest(v) == i.line_hash)
                .ok_or_else(stale)?;
            if !original_valid(before) || body.find(before) != body.rfind(before) {
                return Err(stale());
            }
            let (phase, candidate) = match &i.phase {
                Phase::Ready => ("ready", None),
                Phase::Invalid => ("invalid", None),
                Phase::Unconfirmed => ("unconfirmed", None),
                Phase::Proposed(expr) => {
                    let original = block::canonical(before);
                    let mut answer =
                        original[..original.find("=>").ok_or_else(stale)? + 2].to_string();
                    answer.push_str(expr);
                    if suffix(before, &answer).as_ref() != Some(expr) {
                        return Err(stale());
                    }
                    let after = if let Some(form) = block::parse(before) {
                        let replacement = form.replace(expr).ok_or_else(stale)?;
                        if block::parse(&replacement).is_none() {
                            return Err(stale());
                        }
                        replacement
                    } else {
                        answer
                    };
                    edits.push(scope::Replacement {
                        key: path.clone(),
                        before: before.to_owned(),
                        after: after.clone(),
                    });
                    ("proposed", Some(after))
                }
            };
            steps.push(Step {
                choice: Choice {
                    path: path.clone(),
                    sha256: digest(body),
                    before: before.to_owned(),
                    goal: i.goal.clone(),
                },
                phase: phase.into(),
                attempts: i.attempts,
                candidate,
            });
        }
        let draft = if draft {
            if edits.len() != steps.len() {
                return Err(stale());
            }
            let data = serde_json::to_string(&edits).map_err(storage)?;
            for edit in &mut edits {
                edit.key = digest(&edit.key);
            }
            if data.len() > 16000
                || scope::replace(
                    files,
                    &scope::Patch {
                        snapshot: String::new(),
                        edits,
                    },
                )
                .is_none()
            {
                return Err(invalid());
            }
            Some(data)
        } else {
            None
        };
        let view = View {
            device_peer: self.device.as_ref().map(|d| d.peer.clone()),
            device_task: self
                .device
                .as_ref()
                .and_then(|d| d.pending.as_ref())
                .map(|p| p.task.clone()),
            revision: rev,
            steps,
            used: self.used(),
            budget: self.budget(),
            stale: false,
            draft,
        };
        if self.device.is_some() && view.draft.is_some() {
            agent::automated(&view)?;
        }
        Ok(view)
    }
}

struct Pending {
    rev: String,
    choice: Choice,
    index: usize,
    retry: bool,
}
enum Action {
    Done(Option<View>),
    Generate(Pending),
}

fn model_pin(host: &Host, model: &str) -> Result<String> {
    let m = local_txt::model(host)?;
    if m.view.model_id != model {
        return Err(failure("CHAT_MODEL_CHANGED"));
    }
    let engine = orange_agent_adapter::Engine::Codex;
    let profile = engine.text_profile();
    engine
        .verify_text_profile(&profile)
        .map_err(|_| failure("CODEX_UNAVAILABLE"))?;
    Ok(digest(format!(
        "{}:{profile}",
        m.identity.as_ref().ok_or_else(stale)?.model_sha256
    )))
}

fn prepare(host: &Host, rt: &Runtime, command: &Command, objective: &str) -> Result<Action> {
    let ctx = &command.context;
    let conn = db(&host.root)?;
    let (binding, report, grant) = metadata(host, &conn, ctx)?;
    let saved = read(&conn, ctx)?;
    let action = command.action.as_str();
    if action == "discard" {
        ensure_one(
            conn.execute(
                "DELETE FROM codex_repairs_v1 WHERE project=? AND workspace=? AND revision=?",
                params![ctx.project, ctx.scope.workspace_id, command.revision],
            )
            .map_err(storage)?,
        )?;
        return Ok(Action::Done(None));
    }
    if action == "load" && saved.is_none() {
        return Ok(Action::Done(None));
    }
    let files = inputs(rt, &grant, &report)?;
    if action == "plan"
        && saved.is_none()
        && command.revision.is_empty()
        && command.choices.is_empty()
    {
        let preview = agent::plan(&files, objective)?;
        if grant.is_revoked() {
            return Err(stale());
        }
        return Ok(Action::Done(Some(preview)));
    }
    let (rev, mut batch) = match (action, saved) {
        ("create", None) if command.revision.is_empty() => {
            let (model, target) = match (&command.device_peer, &command.model_id) {
                (Some(peer), None) if command.request_id.is_none() => {
                    let target = device::Binding::new(peer);
                    (target.pin(&conn)?, Some(target))
                }
                (None, Some(id)) => (model_pin(host, id)?, None),
                _ => return Err(invalid()),
            };
            let mut batch = Batch::new(binding, model, &command.choices, &files)?;
            batch.device = target;
            batch.view(String::new(), &files, false)?;
            let rev = save(&conn, ctx, "", &batch)?;
            return Ok(Action::Done(Some(batch.view(rev, &files, false)?)));
        }
        (_, Some((rev, b))) if action == "load" || rev == command.revision => (rev, b),
        _ => return Err(stale()),
    };
    if batch.binding != binding
        || batch
            .device
            .as_ref()
            .is_some_and(|d| !d.pin(&conn).is_ok_and(|pin| pin == batch.model))
    {
        if action == "load" {
            return Ok(Action::Done(Some(View {
                revision: rev,
                device_peer: None,
                device_task: None,
                stale: true,
                steps: vec![],
                used: 0,
                budget: 0,
                draft: None,
            })));
        }
        return Err(stale());
    }
    let view = batch.view(
        rev.clone(),
        &files,
        matches!(action, "draft" | "test_draft" | "feedback"),
    )?;
    if batch.device.is_some() && !matches!(action, "load" | "draft") {
        return Err(failure("REPAIR_DEVICE_REVIEW"));
    }
    if action == "test_draft" {
        let active = &local_txt::model(host)?.view.model_id;
        if model_pin(host, active)? != batch.model {
            return Err(failure("CHAT_MODEL_CHANGED"));
        }
        if grant.is_revoked() {
            return Err(stale());
        }
        agent::automated(&view)?;
        return Ok(Action::Done(Some(view)));
    }
    if matches!(action, "load" | "draft") {
        return Ok(Action::Done(Some(view)));
    }
    let model = model_pin(host, command.model_id.as_deref().ok_or_else(invalid)?)?;
    if batch.model != model {
        return Err(failure("CHAT_MODEL_CHANGED"));
    }
    let (index, choice) = reserve_choice(&mut batch, command, &view, &report, &files)?;
    let rev = save(&conn, ctx, &rev, &batch)?;
    Ok(Action::Generate(Pending {
        rev,
        choice,
        index,
        retry: action == "retry",
    }))
}

fn reserve_choice(
    batch: &mut Batch,
    command: &Command,
    view: &View,
    report: &Report,
    files: &Files,
) -> Result<(usize, Choice)> {
    let action = command.action.as_str();
    let correction = if action == "feedback" {
        Some(agent::feedback(view, report, files)?)
    } else {
        None
    };
    let index = correction.as_ref().map_or(command.index as usize, |v| v.0);
    let choice = view.steps.get(index).ok_or_else(invalid)?.choice.clone();
    if action == "revise" {
        if command.choices.len() != 1 || command.choices[0].sha256 != choice.sha256 {
            return Err(stale());
        }
    } else if !command.choices.is_empty() {
        return Err(invalid());
    }
    batch.reserve(
        index,
        action,
        command.choices.first(),
        report.phase == "unresolved",
    )?;
    let mut choice = choice;
    choice.goal = correction.map_or_else(|| batch.steps[index].goal.clone(), |v| v.1);
    Ok((index, choice))
}

async fn generate(handle: &str, cmd: &Command, p: &Pending) -> Result<String> {
    let ctx = &cmd.context;
    let selected = references::preview(
        handle.into(),
        ctx.project.clone(),
        ctx.scope.clone(),
        vec![p.choice.path.clone()],
    )
    .await?;
    if selected.files.len() != 1
        || selected.files[0].sha256 != p.choice.sha256
        || !selected.files[0].text.contains(&p.choice.before)
    {
        return Err(stale());
    }
    let hint = if p.retry {
        "Previous format was invalid or incomplete. Preserve the signature, include the final semicolon. "
    } else {
        ""
    };
    let question = format!(
        "{hint}Correct the code according to the requirement. {} Output one line only. Format: int name(int x, int y) => expression;\n{}",
        p.choice.goal,
        block::canonical(&p.choice.before)
    );
    references::ask(
        handle.into(),
        ctx.project.clone(),
        ctx.scope.clone(),
        selected,
        cmd.request_id.clone().ok_or_else(invalid)?,
        cmd.model_id.clone().ok_or_else(invalid)?,
        references::Question::Search {
            question,
            term: p
                .choice
                .before
                .lines()
                .next()
                .ok_or_else(invalid)?
                .to_owned(),
        },
    )
    .await
}

pub(crate) async fn run(handle: String, mut command: Command) -> Result<Option<View>> {
    let objective = std::mem::replace(&mut command.context.objective, "codex-batch-v1".into());
    if command.device_peer.is_some() && command.action != "create" {
        return Err(invalid());
    }
    if command.action == "sync_device" {
        return device::sync(handle, command).await.map(Some);
    }
    let cmd = Arc::new(command);
    let h = handle.clone();
    let input = cmd.clone();
    let start = crate::actor::call(handle.clone(), move |registry, rt| {
        if matches!(
            input.action.as_str(),
            "step" | "retry" | "revise" | "feedback"
        ) {
            let signals = registry.signals.lock().map_err(storage)?;
            let (ticket, stop) = signals.chat.as_ref().ok_or_else(stale)?;
            if Some(ticket) != input.request_id.as_ref() || *stop.borrow() {
                return Err(stale());
            }
        }
        prepare(registry.current(&h)?, rt, &input, &objective)
    })
    .await;
    let pending = match start {
        Ok(Action::Generate(p)) => p,
        Ok(Action::Done(v)) => return Ok(v),
        Err(e) => {
            if let Some(id) = &cmd.request_id {
                let _ = crate::actor::cancel_chat(&handle, id);
            }
            return Err(e);
        }
    };
    let answer = match generate(&handle, &cmd, &pending).await {
        Ok(text) => text,
        Err(e) => {
            if let Some(id) = &cmd.request_id {
                let _ = crate::actor::cancel_chat(&handle, id);
            }
            return Err(e);
        }
    };
    let h = handle.clone();
    crate::actor::call(handle, move |registry, rt| {
        let host = registry.current(&h)?;
        let ctx = &cmd.context;
        let conn = db(&host.root)?;
        let (binding, report, grant) = metadata(host, &conn, ctx)?;
        let files = inputs(rt, &grant, &report)?;
        let (rev, mut batch) = read(&conn, ctx)?.ok_or_else(stale)?;
        if rev != pending.rev
            || binding != batch.binding
            || batch.model != model_pin(host, cmd.model_id.as_deref().ok_or_else(stale)?)?
        {
            return Err(stale());
        }
        let step = batch.steps.get_mut(pending.index).ok_or_else(stale)?;
        if !matches!(step.phase, Phase::Unconfirmed) {
            return Err(stale());
        }
        step.phase = match suffix(&pending.choice.before, &answer) {
            Some(expr) => Phase::Proposed(expr),
            None => Phase::Invalid,
        };
        let next = save(&conn, ctx, &rev, &batch)?;
        batch.view(next, &files, false).map(Some)
    })
    .await
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fixture(n: usize) -> (Files, Vec<Choice>) {
        let mut files = Files::new();
        let mut choices = Vec::new();
        for i in 0..n {
            let path = format!("lib/unit{i}.dart");
            let before = format!("int f{i}() => 1;");
            files.insert(path.clone(), before.clone());
            choices.push(Choice {
                path,
                sha256: digest(&before),
                before,
                goal: "Return two".into(),
            });
        }
        (files, choices)
    }
    fn plan(n: usize) -> Batch {
        let (files, choices) = fixture(n);
        Batch::new("binding".into(), "model".into(), &choices, &files).expect("plan")
    }
    #[test]
    fn wrapped_expressions_preserve_the_reviewed_function_and_survive_reopen() {
        let signature = "double average(double x, double y)";
        let original = format!("{signature} {{\r\n  return\r\n    (x -\r\n      y) / 2.0;\r\n}}");
        let path = "lib/average.dart";
        let source = format!("// Visible declaration\r\n{original}\r\n");
        assert_eq!(return_targets(&source), [original.as_str()]);
        assert_eq!(
            block::canonical(&original),
            format!("{signature} => (x - y) / 2.0;")
        );
        let files = Files::from([(path.to_owned(), source)]);
        let mut batch = Batch::new(
            "bound".into(),
            "model".into(),
            &[Choice {
                path: path.into(),
                sha256: digest(&files[path]),
                before: original.clone(),
                goal: "average".into(),
            }],
            &files,
        )
        .unwrap();
        batch.reserve(0, "step", None, false).unwrap();
        let output = format!("{signature} => (x + y) * 0.5;");
        batch.steps[0].phase = Phase::Proposed(suffix(&original, &output).unwrap());
        let reopened: Batch = serde_json::from_slice(&serde_json::to_vec(&batch).unwrap()).unwrap();
        let draft = reopened.view("rev".into(), &files, true).unwrap();
        agent::automated(&draft).unwrap();
        assert_eq!(
            draft.steps[0].candidate,
            Some(format!(
                "{signature} {{\r\n  return\r\n    (x + y) * 0.5;\r\n}}"
            ))
        );
        for bad in [
            "x;\n return y",
            "x +\n (y)(x)",
            "x // comment\n + y",
            "x /*\n*/ + y",
            "x.y",
            "((x)",
        ] {
            assert!(return_targets(&format!("{signature} {{\n  return {bad};\n}}")).is_empty());
        }
    }

    #[test]
    fn reviewed_blocks_survive_checkpoint_and_only_change_the_return_value() {
        let declaration = "int total(int a, int b) {\r\n    return a - b;\r\n  }";
        let source = format!("class Calculator {{\r\n  {declaration}\r\n}}\r\n");
        let other = "bool rising(int a, int b) { return a > b; }";
        let files = Files::from([
            ("lib/total.dart".into(), source.clone()),
            ("lib/rising.dart".into(), other.into()),
        ]);
        let selected = |path: &str, before: &str| Choice {
            path: path.into(),
            before: before.into(),
            sha256: digest(&files[path]),
            goal: "Correct the condition".into(),
        };
        let targets = [
            selected("lib/total.dart", declaration),
            selected("lib/rising.dart", other),
        ];
        assert_eq!(return_targets(&source), [declaration]);
        let mut batch = Batch::new("header".into(), "model".into(), &targets, &files).unwrap();
        for bad in [
            "a(b)",
            "a = b",
            "a++;",
            "a + 2; return b",
            "a /*discard*/",
            "a - b",
        ] {
            assert!(suffix(declaration, &format!("int total(int a, int b) => {bad};")).is_none());
        }
        let lines = [
            "int total(int a, int b) => a + b;",
            "bool rising(int a, int b) => a < b;",
        ];
        for (i, line) in lines.iter().enumerate() {
            batch.reserve(i, "step", None, false).unwrap();
            batch.steps[i].phase = Phase::Proposed(suffix(&targets[i].before, line).unwrap());
        }
        let reopened: Batch = serde_json::from_slice(&serde_json::to_vec(&batch).unwrap()).unwrap();
        let view = reopened.view("rev".into(), &files, true).unwrap();
        agent::automated(&view).unwrap();
        assert_eq!(
            view.steps[0].candidate.as_ref(),
            Some(&declaration.replace("a - b", "a + b"))
        );
        assert_eq!(
            view.steps[1].candidate.as_ref(),
            Some(&other.replace('>', "<"))
        );
        assert_eq!(files["lib/total.dart"], source);
        assert!(return_targets(&format!("{declaration}\n{declaration}")).is_empty());
    }
    #[test]
    fn durable_claim_cannot_replay_or_recover_approval() {
        let folder = tempfile::tempdir_in(
            std::env::temp_dir()
                .canonicalize()
                .expect("real temp directory"),
        )
        .expect("private profile");
        let ctx = Query {
            scope: HostWorkspaceRef {
                workspace_id: "w".into(),
                session_token: "secret-session".into(),
                permission_version: "v".into(),
            },
            project: "p".into(),
            session: "transient".into(),
            reviewed: "receipt".into(),
            objective: "batch".into(),
        };
        let mut batch = plan(2);
        let conn = db(folder.path()).expect("database");
        conn.execute_batch("CREATE TABLE studio_projects_v1(id TEXT PRIMARY KEY); INSERT INTO studio_projects_v1 VALUES('p');").expect("project");
        let first = save(&conn, &ctx, "", &batch).expect("create");
        batch.reserve(0, "step", None, false).expect("claim");
        let second = save(&conn, &ctx, &first, &batch).expect("persist");
        assert!(save(&conn, &ctx, &first, &batch).is_err());
        drop(conn);
        let conn = db(folder.path()).expect("reopen");
        let (rev, mut saved) = read(&conn, &ctx).expect("read").expect("progress");
        assert_eq!(rev, second);
        let bytes = serde_json::to_string(&saved).expect("record");
        for raw in [
            "secret-session",
            "receipt",
            "transient",
            "lib/unit",
            "int f0",
        ] {
            assert!(!bytes.contains(raw));
        }
        assert_eq!(saved.used(), 1);
        assert!(saved.reserve(0, "step", None, false).is_err());
        assert!(saved.reserve(1, "step", None, false).is_err());
        saved
            .reserve(0, "retry", None, false)
            .expect("explicit new attempt");
        assert!(saved.reserve(0, "retry", None, false).is_err());
        forget(folder.path(), "w").expect("revocation");
        assert!(read(&conn, &ctx).expect("cleared").is_none());
        assert!(
            save(&conn, &ctx, &rev, &saved).is_err(),
            "a late response must not resurrect a deleted plan"
        );
    }
    #[test]
    fn retries_preserve_other_steps_and_reject_partial_drafts() {
        let mut batch = plan(4);
        let (files, _) = fixture(4);
        for i in 0..2 {
            batch.reserve(i, "step", None, false).expect("first");
            batch.steps[i].phase = Phase::Invalid;
            batch.reserve(i, "retry", None, false).expect("permitted");
            batch.steps[i].phase = Phase::Proposed(" 2;".into());
        }
        assert!(batch.view("r".into(), &files, true).is_err());
        batch.reserve(2, "step", None, false).expect("first");
        batch.steps[2].phase = Phase::Invalid;
        assert!(batch.reserve(2, "retry", None, false).is_err());
        assert_eq!(batch.used(), 5);
        assert_eq!(batch.budget(), 6);
    }
    #[test]
    fn only_an_unresolved_recheck_can_revise_a_completed_plan() {
        let mut batch = plan(2);
        let (files, mut choices) = fixture(2);
        for i in 0..2 {
            batch.reserve(i, "step", None, false).expect("claim");
            batch.steps[i].phase = Phase::Proposed(" 2;".into());
        }
        let choice = &mut choices[1];
        assert!(batch.reserve(1, "revise", Some(choice), true).is_err());
        choice.goal = "Return three".into();
        assert!(batch.reserve(1, "revise", Some(choice), false).is_err());
        batch
            .reserve(1, "revise", Some(choice), true)
            .expect("revise");
        batch.steps[1].phase = Phase::Proposed(" 3;".into());
        let view = batch.view("new".into(), &files, true).expect("review");
        assert_eq!(view.steps[0].attempts, 1);
        assert_eq!(view.steps[1].attempts, 2);
        assert!(view.draft.expect("draft").contains("int f1() => 3;"));
    }
}
