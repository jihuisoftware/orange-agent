//! A revision consumes no grants. Preserve the completed prefix and charge a
//! confirmed error to the original limit. Unknown outcomes never enter here.
use super::*;

const MAX_EDITS: usize = 8;

pub(super) fn valid(flow: &ExtensionFlow) -> bool {
    let mut ceiling = 4;
    let mut completed = 0;
    if flow.adjustments.len() > MAX_EDITS {
        return false;
    }
    let mut failed = std::collections::HashSet::new();
    for edit in &flow.adjustments {
        let index = edit.completed as usize;
        if index < completed
            || index > flow.completed as usize
            || edit.previous.is_empty()
            || index + edit.previous.len() > ceiling
        {
            return false;
        }
        ceiling = index + edit.previous.len();
        completed = index;
        if let Some(call) = &edit.failed_call {
            if flow.calls.contains(call) || !failed.insert(call) {
                return false;
            }
            ceiling -= 1;
        }
    }
    flow.steps.len() <= ceiling
}

fn amend(mut run: ExtensionFlow, remaining: Vec<FlowBinding>) -> Result<ExtensionFlow> {
    let n = run.completed as usize;
    let error = run.state == "tool_error";
    if !(error || run.state == "ready")
        || n >= run.steps.len()
        || run.adjustments.len() >= MAX_EDITS
    {
        return Err(stale());
    }
    if remaining.is_empty()
        || remaining.len() > run.steps.len() - n - usize::from(error)
        || remaining == run.steps[n..]
    {
        return Err(failure("MCP_FLOW_LIMIT"));
    }
    let failed_call = if error {
        Some(run.calls.pop().ok_or_else(stale)?)
    } else {
        None
    };
    let previous = run.steps.split_off(n);
    run.adjustments.push(FlowAdjustment {
        completed: run.completed,
        previous,
        failed_call,
    });
    // Re-selecting the same tool through another port or installation must
    // not turn an adjustment into an implicit retry.
    for step in &remaining {
        if run.steps.iter().any(|b| b.name == step.name)
            || run
                .adjustments
                .iter()
                .any(|a| a.failed_call.is_some() && a.previous[0].name == step.name)
        {
            return Err(failure("MCP_FLOW_REPLAY"));
        }
    }
    run.steps.extend(remaining);
    run.state = "ready".into();
    if !valid(&run) {
        return Err(stale());
    }
    Ok(run)
}

pub(crate) async fn revise(
    handle: String,
    scope: StudioToolScope,
    expected: ExtensionFlow,
    remaining: Vec<FlowBinding>,
) -> Result<ExtensionFlow> {
    local(&handle, move |h| {
        if h.extensions
            .flight
            .as_ref()
            .is_some_and(|f| f.stop.receiver_count() != 0)
        {
            return Err(failure("MCP_BUSY"));
        }
        let mut c = db(h)?;
        let tx = c
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
            .map_err(storage)?;
        let authority = ToolAuthority::capture(h, &tx, Some(scope.clone()))?;
        let (old, run) = load(&tx, &scope, &expected.id)?.ok_or_else(stale)?;
        if run != expected {
            return Err(stale());
        }
        let next = amend(run, remaining)?;
        bindings(h, &tx, &next)?;
        let source: String = tx
            .query_row(
                "SELECT source FROM studio_extension_flows_v1 WHERE id=?",
                [&next.id],
                |r| r.get(0),
            )
            .map_err(storage)?;
        if tx
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM studio_extension_flows_v1
              WHERE project=? AND session IS ? AND source=? AND id<>?
              AND state IN ('unknown','ready'))",
                params![scope.project_id, scope.session_id, source, next.id],
                |r| r.get::<_, bool>(0),
            )
            .map_err(storage)?
        {
            return Err(failure("MCP_FLOW_EXISTS"));
        }
        let commitment = hash(&(
            "flow-plan",
            &next.steps,
            &next.skill_digest,
            &next.skill_revision,
            &source,
        ))?;
        let n = tx
            .execute(
                "UPDATE studio_extension_flows_v1 SET record=?,commitment=?,state='ready'
             WHERE id=? AND commitment=? AND state=?",
                params![
                    serde_json::to_string(&next).map_err(storage)?,
                    commitment,
                    next.id,
                    old,
                    expected.state
                ],
            )
            .map_err(storage)?;
        if n != 1 {
            return Err(stale());
        }
        authority.check(h, &tx)?;
        tx.commit().map_err(storage)?;
        if h.extensions
            .batch
            .iter()
            .any(|p| p.step.as_ref().is_some_and(|s| s.run == next.id))
        {
            h.extensions.batch.clear();
        }
        if h.extensions
            .output
            .as_ref()
            .is_some_and(|o| next.calls.contains(&o.id))
        {
            h.extensions.output = None;
        }
        Ok(next)
    })
    .await
}

#[cfg(test)]
mod tests {
    use super::*;

    fn binding(name: &str) -> FlowBinding {
        FlowBinding {
            pin: name.into(),
            revision: "1".into(),
            name: name.into(),
            field: "text".into(),
        }
    }
    fn error() -> ExtensionFlow {
        ExtensionFlow {
            id: "run".into(),
            steps: vec![binding("one"), binding("two"), binding("three")],
            calls: vec!["success".into(), "error".into()],
            completed: 1,
            state: "tool_error".into(),
            created_unix: "123".into(),
            adjustments: vec![],
            summary_engine: None,
            skill_digest: None,
            skill_revision: None,
        }
    }
    #[test]
    fn adjusts_only_unclaimed_slots_and_never_retries_failed_step() {
        let run = error();
        for remaining in [
            vec![],
            vec![binding("one")],
            vec![binding("two")],
            vec![binding("three"), binding("four")],
        ] {
            assert!(amend(run.clone(), remaining).is_err());
        }
        let next = amend(run, vec![binding("three")]).unwrap();
        assert_eq!(next.calls, ["success"]);
        assert_eq!(next.completed, 1);
        assert_eq!(next.steps, [binding("one"), binding("three")]);
        assert_eq!(next.adjustments[0].failed_call.as_deref(), Some("error"));
        assert!(amend(next.clone(), vec![binding("two")]).is_err());
        assert!(amend(next.clone(), vec![binding("a"), binding("b")]).is_err());
        let reopened = decode(
            next.id.clone(),
            next.state.clone(),
            serde_json::to_string(&next).unwrap(),
        )
        .unwrap();
        assert!(reopened == next);
    }
    #[test]
    fn unknown_completed_and_cancelled_do_not_grant_replanning() {
        let mut run = error();
        for status in ["unknown", "completed", "cancelled"] {
            run.state = status.into();
            assert!(amend(run.clone(), vec![binding("new")]).is_err());
        }
    }
    #[test]
    fn disallow_implicit_media_and_unsafe_annotations() {
        let raw = json!({"name":"example","inputSchema":{"type":"object","required":["text"],"properties":{"text":{"type":"string"}},"additionalProperties":false},"annotations":{"readOnlyHint":true,"destructiveHint":false,"openWorldHint":false}});
        let entry = Entry::parse(1234, "local", "1", raw.clone()).unwrap();
        let mut plugin = ExtensionPlugin {
            tool: entry.tool.clone(),
            revision: "1".into(),
            enabled: false,
        };
        assert_eq!(text_field(&plugin, &entry), Err("disabled"));
        plugin.enabled = true;
        assert_eq!(text_field(&plugin, &entry), Ok("text"));
        for key in ["destructiveHint", "openWorldHint"] {
            let mut value = raw.clone();
            value["annotations"][key] = json!(true);
            let changed = Entry::parse(1234, "local", "1", value).unwrap();
            assert_eq!(text_field(&plugin, &changed), Err("permissions"));
        }
        let mut value = raw;
        value["inputSchema"]["properties"]["other"] = json!({"type":"string"});
        let changed = Entry::parse(1234, "local", "1", value).unwrap();
        assert_eq!(text_field(&plugin, &changed), Err("schema"));
    }
}
