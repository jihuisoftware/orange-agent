//! Draft-only planning and review. A proposed graph has no dispatch authority.
use super::*;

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

pub(super) fn explicit_collaboration(objective: &str) -> bool {
    let lower = objective.to_ascii_lowercase();
    [
        "多agent",
        "多 agent",
        "multi-agent",
        "双分支",
        "两个分支",
        "双视角",
    ]
    .iter()
    .any(|s| lower.contains(s))
}

pub(crate) fn suggest(objective: String, required: String, codex: bool) -> Result<MissionPlan> {
    let objective = objective.trim().to_owned();
    if !text(&objective, 600) {
        return Err(invalid());
    }
    let ordered = [
        "然后",
        "最后",
        "接着",
        "再将",
        "之后",
        "依次",
        "根据上",
        "随后",
        "先把",
        "then ",
        "finally ",
        "next ",
        "sequentially",
        "after ",
    ]
    .iter()
    .any(|s| objective.to_lowercase().contains(s));
    let explicit = explicit_collaboration(&objective);
    let parts: Vec<_> = objective
        .split(['，', ',', '；', ';', '。', '、', '\n'])
        .map(str::trim)
        .filter(|s| {
            !s.is_empty()
                && !matches!(
                    s.to_ascii_lowercase().as_str(),
                    "多agent" | "多 agent" | "multi-agent" | "请多 agent" | "请多agent"
                )
        })
        .collect();
    if !ordered && explicit && parts.len() <= 1 {
        return pair(objective, required, codex);
    }
    if explicit && parts.len() > 6 {
        return Err(failure("MISSION_REPLAN_LIMIT"));
    }
    // Preserve order when the request declares dependencies. For a single
    // goal, produce independent analyses rather than copy the same assignment.
    let jobs = if (2..=6).contains(&parts.len()) && parts.iter().all(|p| p.len() <= 480) {
        parts
            .iter()
            .map(|s| {
                let hint = if s.contains("成本") || s.contains("预算") || s.contains("报价") {
                    "核对单位、数量、计算依据和缺失数据。"
                } else if s.contains("风险") || s.contains("隐私") || s.contains("安全") {
                    "指出限制与反例，标明需要人工确认的风险。"
                } else if s.contains("验证") || s.contains("测试") || s.contains("验收") {
                    "列出可验证的条件和未实测项，不声称测试通过。"
                } else if s.contains("调研") || s.contains("来源") || s.contains("文档") {
                    "仅引用已有材料，缺少依据时明确指出，不编造网址。"
                } else {
                    "说明结论、依据和未确认项。"
                };
                format!("只处理这一项：{s}。{hint}")
            })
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
    // A stage boundary after independent items joins the previous stage.
    // Inputs always include the plan, leaving at most three branch slots.
    // Keep the conservative chain if a complete join would not fit.
    let stages = stage_inputs(&parts, jobs.len());
    let parallel = stages
        .as_ref()
        .map_or(!ordered, |deps| deps.windows(2).any(|w| w[0] == w[1]));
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
        if let Some(deps) = &stages {
            inputs.extend(deps[i].iter().map(|&j| branches[j]));
        } else if ordered && i > 0 {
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
        parallel: parallel.then_some(true),
        assignments: tasks,
        budget: 2048,
        automatic: explicit,
        delay_seconds: 0,
        window_seconds: 86400,
    };
    validate_plan(&plan)?;
    Ok(plan)
}

/// Independent readers share no working state. With no evidence of two
/// available inference slots the scheduler claims only one at a time.
pub(super) fn pair(objective: String, required: String, codex: bool) -> Result<MissionPlan> {
    let mut proposal = task(
        "proposal",
        "writer",
        "独立提出可行方案和验收依据。注明来源为目标原文或推断，未知信息写待核实。第一行写「方案」。",
        &[],
    );
    proposal.required_text = "方案".into();
    let mut audit = task(
        "audit",
        "writer",
        "独立找出限制、反例和缺失证据，区分原文与推断。第一行写「风险」。",
        &[],
    );
    audit.required_text = "风险".into();
    let mut merge = task(
        "final",
        "editor",
        "合并两份只读意见。标注来源 [proposal] 和 [audit]，保留分歧、缺失证据与待确认事项，不声称已执行。",
        &["proposal", "audit"],
    );
    merge.required_text = if required.trim().is_empty() {
        "结论".into()
    } else {
        required.trim().into()
    };
    let plan = MissionPlan {
        objective,
        assignments: vec![proposal, audit, merge],
        engine: codex.then(|| Engine::Codex.text_profile()),
        parallel: None,
        budget: 1024,
        automatic: true,
        delay_seconds: 0,
        window_seconds: 86400,
    };
    validate_plan(&plan)?;
    Ok(plan)
}

// A conservative structured-field comparison. Free-form disagreements
// remain the responsibility of the critic and the human reviewing the merge.
pub(super) fn conflicts(m: &Mission) -> Vec<String> {
    merge::summaries(m)
}

fn stage_inputs(parts: &[&str], jobs: usize) -> Option<Vec<Vec<usize>>> {
    if parts.len() != jobs
        || parts.len() < 2
        || parts
            .iter()
            .any(|s| s.contains("依次") || s.to_ascii_lowercase().contains("sequentially"))
    {
        return None;
    }
    let mut groups: Vec<Vec<usize>> = vec![vec![]];
    for (index, part) in parts.iter().enumerate() {
        let folded = part.to_ascii_lowercase();
        if index > 0
            && [
                "然后",
                "接着",
                "随后",
                "最后",
                "再",
                "根据上",
                "then ",
                "finally ",
                "next ",
                "after ",
            ]
            .iter()
            .any(|s| folded.starts_with(s))
        {
            if groups.last()?.len() > 3 {
                return None;
            }
            groups.push(vec![]);
        }
        groups.last_mut()?.push(index);
    }
    if groups.len() == 1 {
        return None;
    }
    let mut deps = vec![vec![]; jobs];
    for pair in groups.windows(2) {
        for &idx in &pair[1] {
            deps[idx] = pair[0].clone();
        }
    }
    Some(deps)
}
