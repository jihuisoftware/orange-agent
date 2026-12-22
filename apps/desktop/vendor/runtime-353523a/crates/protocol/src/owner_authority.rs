//! The owner route is a read-only observation, including when the home is frozen.
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum AuthorityState {
    Legacy,
    Fenced,
    Active,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum HomeDomain {
    Us,
    Jp,
    Cn,
    Hk,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct AuthorityBinding {
    pub owner_id: String,
    pub state: AuthorityState,
    pub home_domain: Option<HomeDomain>,
    pub authority_epoch: String,
    pub policy_version: Option<String>,
}

impl<'de> Deserialize<'de> for AuthorityBinding {
    fn deserialize<D: serde::Deserializer<'de>>(decoder: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        #[serde(deny_unknown_fields)]
        struct Wire {
            owner_id: String,
            state: AuthorityState,
            #[serde(deserialize_with = "Option::deserialize")]
            home_domain: Option<HomeDomain>,
            authority_epoch: String,
            #[serde(deserialize_with = "Option::deserialize")]
            policy_version: Option<String>,
        }
        let w = Wire::deserialize(decoder)?;
        let canonical = |s: &str| {
            s.parse::<i64>()
                .ok()
                .filter(|n| *n >= 0 && n.to_string() == s)
        };
        let epoch = canonical(&w.authority_epoch)
            .ok_or_else(|| serde::de::Error::custom("invalid authority epoch"))?;
        let assigned = w.home_domain.is_some();
        if !crate::valid_id(&w.owner_id)
            || assigned != (epoch > 0)
            || assigned != w.policy_version.is_some()
            || w.policy_version
                .as_deref()
                .is_some_and(|s| canonical(s).is_none_or(|n| n == 0))
            || (w.state == AuthorityState::Active && !assigned)
            || (w.state == AuthorityState::Legacy && assigned)
        {
            return Err(serde::de::Error::custom(
                "inconsistent owner authority binding",
            ));
        }
        Ok(Self {
            owner_id: w.owner_id,
            state: w.state,
            home_domain: w.home_domain,
            authority_epoch: w.authority_epoch,
            policy_version: w.policy_version,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn preserve_large_epochs_and_reject_inconsistent_or_extended_authority() {
        let bound = json!({"owner_id":"owner:source","state":"active","home_domain":"jp",
                         "authority_epoch":"9007199254740993","policy_version":"1"});
        let legacy = json!({"owner_id":"a","state":"legacy","authority_epoch":"0","home_domain":null,"policy_version":null});
        assert!(serde_json::from_value::<AuthorityBinding>(legacy.clone()).is_ok());
        for field in ["home_domain", "policy_version"] {
            let mut missing = legacy.clone();
            missing
                .as_object_mut()
                .expect("binding object")
                .remove(field);
            assert!(serde_json::from_value::<AuthorityBinding>(missing).is_err());
        }
        let parsed: AuthorityBinding =
            serde_json::from_value(bound.clone()).expect("valid owner route");
        assert_eq!(serde_json::to_value(parsed).expect("route JSON"), bound);
        for (field, value) in [
            ("authority_epoch", json!(1)),
            ("authority_epoch", json!("01")),
            ("policy_version", json!("0")),
            ("state", json!("legacy")),
            ("home_domain", json!("unknown")),
            ("writer_login", json!("private")),
        ] {
            let mut invalid = bound.clone();
            invalid[field] = value;
            assert!(serde_json::from_value::<AuthorityBinding>(invalid).is_err());
        }
    }
}
