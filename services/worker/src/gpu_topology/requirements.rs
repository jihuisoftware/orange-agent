//! Per-rank memory requirements for an exact model, execution profile and physical topology.
use super::{Sample, observe_sample, valid_selection};
use crate::gpu_inventory::InventoryStatus;
use orange_protocol::{request_digest, valid_digest};
use serde::{Deserialize, Serialize};

#[derive(Debug, thiserror::Error)]
#[error("invalid same-host GPU group requirements")]
pub struct InvalidRequirements;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Rank {
    rank: u8,
    uuid: String,
    required_mib: String,
}
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Requirements {
    version: u8,
    model_sha256: String,
    execution_digest: String,
    topology_sha256: String,
    ranks: Vec<Rank>,
}
#[derive(Debug, Copy, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
enum Decision {
    Fits,
    BelowRequiredCapacity,
    AvailableMemoryUnknown,
    BelowRequiredFree,
    TopologyMismatch,
    ProbeUnavailable,
}
#[derive(Debug, Serialize)]
struct RankAssessment {
    rank: u8,
    uuid: String,
    required_mib: String,
    total_mib: String,
    lower_observed_free_mib: Option<String>,
    decision: Decision,
}
#[derive(Debug, Serialize)]
pub struct Assessment {
    #[serde(skip)]
    observed_at: std::time::Instant,
    #[serde(skip)]
    model: String,
    #[serde(skip)]
    execution: String,
    version: u8,
    requirements_sha256: String,
    expected_topology_sha256: String,
    observed_topology_sha256: Option<String>,
    probe_status: InventoryStatus,
    decision: Decision,
    ranks: Vec<RankAssessment>,
}
pub(crate) struct GroupFit<'a> {
    pub digest: &'a str,
    pub model: &'a str,
    pub execution: &'a str,
    pub devices: Vec<&'a str>,
}

impl Assessment {
    pub(crate) fn current_fit(&self) -> bool {
        self.matches() && self.observed_at.elapsed() <= std::time::Duration::from_secs(15)
    }
    #[cfg(test)]
    pub(crate) fn age_fixture(&mut self) {
        self.observed_at = std::time::Instant::now() - std::time::Duration::from_secs(16);
    }
    pub(crate) fn local_reservation(&self) -> Option<GroupFit<'_>> {
        if !self.current_fit() {
            return None;
        }
        Some(GroupFit {
            digest: &self.requirements_sha256,
            model: &self.model,
            execution: &self.execution,
            devices: self.ranks.iter().map(|r| r.uuid.as_str()).collect(),
        })
    }
    pub fn matches(&self) -> bool {
        self.decision == Decision::Fits
    }
}
fn canonical(raw: &str) -> Option<u64> {
    raw.parse::<u64>()
        .ok()
        .filter(|v| v.to_string() == raw && *v > 0)
}
impl Requirements {
    pub fn parse(bytes: &[u8]) -> Result<Self, InvalidRequirements> {
        if bytes.len() > 8192 {
            return Err(InvalidRequirements);
        }
        let value: Self = serde_json::from_slice(bytes).map_err(|_| InvalidRequirements)?;
        value.validate()?;
        Ok(value)
    }
    fn validate(&self) -> Result<(), InvalidRequirements> {
        if self.version != 1
            || ![
                &self.model_sha256,
                &self.execution_digest,
                &self.topology_sha256,
            ]
            .into_iter()
            .all(|v| valid_digest(v))
            || !matches!(self.ranks.len(), 2 | 4)
            || !valid_selection(&self.ids())
            || !self
                .ranks
                .iter()
                .enumerate()
                .all(|(i, r)| usize::from(r.rank) == i && canonical(&r.required_mib).is_some())
        {
            return Err(InvalidRequirements);
        }
        Ok(())
    }
    fn ids(&self) -> Vec<String> {
        self.ranks.iter().map(|r| r.uuid.clone()).collect()
    }
    pub fn policy_digest(&self) -> Result<String, InvalidRequirements> {
        self.validate()?;
        request_digest("worker.local.gpu-ranks.v1", self).map_err(|_| InvalidRequirements)
    }
    pub async fn assess(&self) -> Result<Assessment, InvalidRequirements> {
        self.validate()?;
        let started = std::time::Instant::now();
        let mut report = self.assess_sample(observe_sample(&self.ids()).await)?;
        report.observed_at = started;
        Ok(report)
    }
    fn assess_sample(
        &self,
        sample: Result<Sample, InventoryStatus>,
    ) -> Result<Assessment, InvalidRequirements> {
        let mut result = Assessment {
            observed_at: std::time::Instant::now(),
            model: self.model_sha256.clone(),
            execution: self.execution_digest.clone(),
            version: 1,
            requirements_sha256: self.policy_digest()?,
            expected_topology_sha256: self.topology_sha256.clone(),
            observed_topology_sha256: None,
            probe_status: InventoryStatus::Observed,
            decision: Decision::Fits,
            ranks: Vec::new(),
        };
        let sample = match sample {
            Err(error) => {
                result.probe_status = error;
                result.decision = Decision::ProbeUnavailable;
                return Ok(result);
            }
            Ok(s) => s,
        };
        result.observed_topology_sha256 = Some(sample.topology.topology_sha256.clone());
        if self.topology_sha256 != sample.topology.topology_sha256 {
            result.decision = Decision::TopologyMismatch;
            return Ok(result);
        }
        for rank in &self.ranks {
            let card = sample
                .topology
                .cards
                .iter()
                .find(|c| c.uuid == rank.uuid)
                .ok_or(InvalidRequirements)?;
            let required = canonical(&rank.required_mib).ok_or(InvalidRequirements)?;
            let total = canonical(&card.total_mib).ok_or(InvalidRequirements)?;
            let free = *sample.free.get(&rank.uuid).ok_or(InvalidRequirements)?;
            let decision = match free {
                _ if total < required => Decision::BelowRequiredCapacity,
                None => Decision::AvailableMemoryUnknown,
                Some(n) if n < required => Decision::BelowRequiredFree,
                Some(_) => Decision::Fits,
            };
            result.ranks.push(RankAssessment {
                rank: rank.rank,
                uuid: rank.uuid.clone(),
                required_mib: rank.required_mib.clone(),
                total_mib: card.total_mib.clone(),
                lower_observed_free_mib: free.map(|n| n.to_string()),
                decision,
            });
        }
        for failure in [
            Decision::BelowRequiredCapacity,
            Decision::AvailableMemoryUnknown,
            Decision::BelowRequiredFree,
        ] {
            if result.ranks.iter().any(|r| r.decision == failure) {
                result.decision = failure;
                break;
            }
        }
        Ok(result)
    }
}

#[cfg(test)]
pub(crate) fn fit_fixture(devices: &[String]) -> (String, Assessment) {
    // Declared matrix and memory observations go through the production parser and policy matcher.
    let names = (0..devices.len())
        .map(|i| format!("GPU{i}"))
        .collect::<Vec<_>>();
    let rows = devices
        .iter()
        .enumerate()
        .map(|(i, id)| {
            format!(
                "{i}, {id}, 0000:{:02x}:00.0, 600.01, 100, 90, fixture",
                i + 1
            )
        })
        .collect::<Vec<_>>()
        .join(
            "
",
        );
    let matrix = std::iter::once(names.join(" "))
        .chain(names.iter().enumerate().map(|(i, n)| {
            format!(
                "{n} {}",
                (0..names.len())
                    .map(|j| if i == j { "X" } else { "NV2" })
                    .collect::<Vec<_>>()
                    .join(" ")
            )
        }))
        .collect::<Vec<_>>()
        .join(
            "
",
        );
    let observation = super::sampled(rows.as_bytes(), matrix.as_bytes(), rows.as_bytes(), devices)
        .expect("group driver fixture");
    let request = Requirements {
        version: 1,
        model_sha256: "a".repeat(64),
        execution_digest: "b".repeat(64),
        topology_sha256: observation.topology.topology_sha256.clone(),
        ranks: devices
            .iter()
            .enumerate()
            .map(|(rank, uuid)| Rank {
                rank: u8::try_from(rank).expect("2/4 ranks"),
                uuid: uuid.to_owned(),
                required_mib: "50".into(),
            })
            .collect(),
    };
    (
        request.policy_digest().expect("bound policy"),
        request
            .assess_sample(Ok(observation))
            .expect("per-rank capacity"),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::gpu_topology::{Sample, sampled};
    use serde_json::{Value, json};
    const ONE: &str = "GPU-5a000000-bba0-4000-8000-000000000001";
    const TWO: &str = "GPU-5a000000-bba0-4000-8000-000000000002";
    fn sample(first: &str, second: &str, then_first: &str, then_second: &str) -> Sample {
        let rows = |a: &str, b: &str| {
            format!(
                "0, {ONE}, 0000:01:00.0, 600.01, 100, {a}, simulated\n1, {TWO}, 0000:02:00.0, 600.01, 80, {b}, simulated"
            )
        };
        sampled(
            rows(first, second).as_bytes(),
            b"GPU0 GPU1\nGPU0 X NV2\nGPU1 NV2 X",
            rows(then_first, then_second).as_bytes(),
            &[ONE.into(), TWO.into()],
        )
        .expect("observed physical pair fixture")
    }
    fn body(s: &Sample, x: &str, y: &str) -> Value {
        json!({"version":1,"model_sha256":"a".repeat(64),"execution_digest":"b".repeat(64),"topology_sha256":s.topology.topology_sha256,
            "ranks":[{"rank":0,"uuid":ONE,"required_mib":x},{"rank":1,"uuid":TWO,"required_mib":y}]})
    }
    fn req(v: &Value) -> Requirements {
        Requirements::parse(&serde_json::to_vec(v).expect("requirements JSON"))
            .expect("valid requirements")
    }
    #[test]
    fn a_surplus_on_one_card_cannot_cover_another_rank_and_equal_per_card_limits_fit() {
        let fixture = sample("95", "20", "90", "13");
        let requirements = req(&body(&fixture, "20", "14"));
        let fit = requirements
            .assess_sample(Ok(fixture))
            .expect("compare two snapshots");
        assert_eq!(fit.decision, Decision::BelowRequiredFree);
        assert_eq!(fit.ranks[0].lower_observed_free_mib.as_deref(), Some("90"));
        assert_eq!(fit.ranks[1].lower_observed_free_mib.as_deref(), Some("13"));
        let next = sample("20", "14", "30", "15");
        let ok = requirements
            .assess_sample(Ok(next))
            .expect("exact thresholds");
        assert!(ok.matches());
        assert_eq!(fit.requirements_sha256, ok.requirements_sha256);
        let partial = sample("50", "N/A", "50", "40");
        assert_eq!(
            requirements
                .assess_sample(Ok(partial))
                .expect("unknown free memory")
                .decision,
            Decision::AvailableMemoryUnknown
        );
        let small = sample("N/A", "80", "N/A", "80");
        assert_eq!(
            req(&body(&small, "1", "85"))
                .assess_sample(Ok(small))
                .expect("physical capacity")
                .decision,
            Decision::BelowRequiredCapacity
        );
    }
    #[test]
    fn profile_reordering_and_model_changes_are_bound_and_substituted_topology_is_refused() {
        let fixture = sample("99", "79", "99", "79");
        let mut b = body(&fixture, "1", "1");
        let first = req(&b)
            .assess_sample(Err(InventoryStatus::UnsupportedPlatform))
            .expect("no GPU");
        assert_eq!(first.decision, Decision::ProbeUnavailable);
        assert!(first.ranks.is_empty());
        b["ranks"][0]["uuid"] = TWO.into();
        b["ranks"][1]["uuid"] = ONE.into();
        let swapped = req(&b)
            .assess_sample(Ok(fixture))
            .expect("bound rank order");
        assert_eq!(swapped.ranks[0].uuid, TWO);
        assert_ne!(first.requirements_sha256, swapped.requirements_sha256);
        b["execution_digest"] = "d".repeat(64).into();
        let other = req(&b)
            .assess_sample(Ok(sample("99", "79", "99", "79")))
            .expect("separate profile");
        assert_ne!(swapped.requirements_sha256, other.requirements_sha256);
        b["topology_sha256"] = "e".repeat(64).into();
        let mismatch = req(&b)
            .assess_sample(Ok(sample("99", "79", "99", "79")))
            .expect("compare exact topology");
        assert_eq!(mismatch.decision, Decision::TopologyMismatch);
        assert!(mismatch.ranks.is_empty());
    }
    #[test]
    fn request_and_results_obey_separate_non_executing_wire_schemas() {
        let mut spec: Value = serde_json::from_str(include_str!(
            "../../../../server/contracts/json-schema/local-gpu-rank-assessment.v1.json"
        ))
        .expect("contract");
        let snapshot = sample("15", "12", "10", "11");
        let body = body(&snapshot, "10", "11");
        spec["$ref"] = "#/$defs/Requirements".into();
        assert!(
            jsonschema::validator_for(&spec)
                .expect("requirements validator")
                .is_valid(&body)
        );
        let requirements = req(&body);
        spec["$ref"] = "#/$defs/Assessment".into();
        let schema = jsonschema::validator_for(&spec).expect("assessment validator");
        let mut accepted = serde_json::to_value(
            requirements
                .assess_sample(Ok(snapshot))
                .expect("assessment"),
        )
        .expect("wire");
        assert!(schema.is_valid(&accepted));
        accepted["launch"] = true.into();
        assert!(!schema.is_valid(&accepted));
        let unavailable = serde_json::to_value(
            requirements
                .assess_sample(Err(InventoryStatus::DriverToolUnavailable))
                .expect("unavailable"),
        )
        .expect("wire");
        assert!(schema.is_valid(&unavailable));
    }
    #[test]
    fn malformed_ranks_and_dangerous_unknown_fields_are_rejected_before_probing() {
        let s = sample("10", "8", "10", "8");
        let valid = body(&s, "1", "1");
        for (path, value) in [
            ("/ranks/0/required_mib", json!("01")),
            ("/ranks/0/required_mib", json!("18446744073709551616")),
            ("/ranks/1/required_mib", json!(2)),
            ("/ranks/0/required_mib", json!("0")),
            ("/ranks/1/rank", json!(0)),
            ("/ranks/1/uuid", json!(ONE)),
            ("/model_sha256", json!("alias")),
            ("/version", json!(2)),
            ("/ranks", json!([])),
        ] {
            let mut bad = valid.clone();
            *bad.pointer_mut(path).expect("fixture path") = value;
            assert!(
                Requirements::parse(&serde_json::to_vec(&bad).expect("fixture JSON")).is_err(),
                "{path}"
            );
        }
        let mut bad = valid;
        bad["launch_command"] = "unapproved".into();
        assert!(
            Requirements::parse(&serde_json::to_vec(&bad).expect("unexpected launch field"))
                .is_err()
        );
        assert!(Requirements::parse(&vec![b' '; 8193]).is_err());
    }
}
