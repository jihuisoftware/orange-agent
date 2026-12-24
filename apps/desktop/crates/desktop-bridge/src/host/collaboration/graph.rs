//! Draft-only planning and review. A proposed graph has no dispatch authority.
use super::*;
use std::collections::BTreeMap;

fn task(slot: &str, role: &str, instruction: &str, inputs: &[&str]) -> AgentAssignment {
    AgentAssignment {
        slot: slot.into(),
        role: role.into(),
        instruction: instruction.into(),
        inputs: inputs.iter().map(|s| s.to_string()).collect(),
        required_text: String::new(),
        forbidden_text: String::new(),
        quote_input: None,
        limit: if role == "editor" { 256 } else { 128 },
        repair_once: false,
    }
}

pub(crate) fn suggest(objective: String, required: String, codex: bool) -> Result<MissionPlan> {
    let objective = objective.trim().to_owned();
    if !text(&objective, 600) {
        return Err(invalid());
    }
    let ordered = [
        "然后",
        "再将",
        "之后",
        "依次",
        "根据上",
        "随后",
        "先把",
        " then ",
        "after ",
    ]
    .iter()
    .any(|s| objective.to_lowercase().contains(s));
    let parts: Vec<_> = objective
        .split(['，', ',', '；', ';', '。', '、', '\n'])
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .collect();
    // Preserve order when the request declares dependencies. For a single
    // goal, produce independent analyses rather than copy the same assignment.
    let jobs = if (2..=6).contains(&parts.len()) && parts.iter().all(|p| p.len() <= 480) {
        parts
            .iter()
            .map(|s| format!("只处理这一项：{s}。说明结论、依据和未确认项。"))
            .collect::<Vec<_>>()
    } else if ordered {
        vec![
            "整理前置要求和先后顺序，明确执行条件。".into(),
            "根据前置要求，给出后续方案和验证方法。".into(),
        ]
    } else {
        vec![
            "提出解决方案，列出可执行步骤和验收条件。".into(),
            "独立检查约束、风险和缺失的证据，提出替代方案。".into(),
        ]
    };
    let mut tasks = vec![task(
        "plan",
        "planner",
        "将目标拆成可核对的工作项，指出各项依赖和完成条件。不要假设已经执行操作。",
        &[],
    )];
    let names = ["part_a", "part_b", "part_c", "part_d", "part_e", "part_f"];
    let branches = &names[..jobs.len()];
    for (i, job) in jobs.iter().enumerate() {
        let mut inputs = vec!["plan"];
        if ordered && i > 0 {
            inputs.push(branches[i - 1]);
        }
        tasks.push(task(branches[i], "writer", job, &inputs));
    }
    // Keep the declared fan-in small. Each reviewer sees only one group;
    // the editor receives those summaries with their original slot labels.
    let inputs = if branches.len() <= 3 {
        tasks.push(task(
            "review",
            "critic",
            "按来源逐项复核各分支，标明互相矛盾的说法与未核实项。",
            branches,
        ));
        let mut inputs = branches.to_vec();
        inputs.push("review");
        inputs
    } else {
        let (left, right) = branches.split_at(branches.len().div_ceil(2));
        for (slot, group) in [("review_a", left), ("review_b", right)] {
            tasks.push(task(
                slot,
                "critic",
                "逐项概括输入，保留各分支编号、结论和必要数字，注明分歧与未核实项。",
                group,
            ));
        }
        vec!["review_a", "review_b"]
    };
    let mut editor = task(
        "final",
        "editor",
        "结合复核意见合并结果。保留分歧和来源，不把推测写成已经证实的事实。",
        &inputs,
    );
    editor.required_text = if required.trim().is_empty() {
        "结论".into()
    } else {
        required.trim().into()
    };
    tasks.push(editor);
    let plan = MissionPlan {
        objective,
        engine: codex.then(|| Engine::Codex.text_profile()),
        parallel: (!ordered).then_some(true),
        assignments: tasks,
        budget: 2048,
        automatic: false,
        delay_seconds: 0,
        window_seconds: 86400,
    };
    validate_plan(&plan)?;
    Ok(plan)
}

// A conservative structured-field comparison. Free-form disagreements
// remain the responsibility of the critic and the human reviewing the merge.
pub(super) fn conflicts(m: &Mission) -> Vec<String> {
    if m.plan.parallel != Some(true) {
        return vec![];
    }
    let mut seen = BTreeMap::new();
    let mut differing = BTreeSet::new();
    for (a, p) in m.plan.assignments.iter().zip(&m.progress) {
        if a.role != "writer" || p.state != "passed" {
            continue;
        }
        for row in p.output.as_deref().unwrap_or_default().lines().take(128) {
            let Some((field, value)) = row.trim().split_once(['=', ':', '：']) else {
                continue;
            };
            let name = field.trim().to_lowercase();
            let value = value.trim();
            if name.is_empty()
                || name.len() > 64
                || !name
                    .chars()
                    .all(|c| c.is_alphanumeric() || matches!(c, '_' | '-' | ' '))
                || value.is_empty()
            {
                continue;
            }
            let (prior, slot) = seen.entry(name.clone()).or_insert((value, a.slot.as_str()));
            if *prior != value && *slot != a.slot {
                differing.insert(format!("{name} · {slot} / {}", a.slot));
            }
        }
    }
    differing.into_iter().take(32).collect()
}
