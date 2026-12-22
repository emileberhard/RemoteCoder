pub(crate) mod handoff;
pub(crate) mod store;

use anyhow::{Result, ensure};
use serde::{Deserialize, Serialize};
use serde_json::Value;

pub(crate) use crate::providers::ConversationProvider as Harness;

pub(crate) const MAX_ID_BYTES: usize = 512;
pub(crate) const HISTORY_ONLY: &str = "antigravity:history";
pub(crate) const SWITCH_CONTEXT: &str = "remote_coder_switch_context";

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct Selection {
    pub provider: Harness,
    pub model: String,
    #[serde(default)]
    pub effort: Option<String>,
    #[serde(default)]
    pub route: Option<String>,
    #[serde(default)]
    pub service_tier: Option<String>,
    #[serde(default)]
    pub summary: Option<String>,
}

impl Selection {
    pub(crate) fn validate(&self) -> Result<()> {
        ensure!(
            !self.model.trim().is_empty() && self.model.len() <= 512,
            "selection.model must contain 1–512 bytes"
        );
        for (name, value, limit) in [
            ("effort", &self.effort, 64),
            ("serviceTier", &self.service_tier, 64),
            ("summary", &self.summary, 64),
        ] {
            ensure!(
                value
                    .as_deref()
                    .is_none_or(|value| !value.trim().is_empty() && value.len() <= limit),
                "selection.{name} must be null or contain 1–{limit} bytes"
            );
        }
        ensure!(
            self.route
                .as_deref()
                .is_none_or(crate::providers::claude::valid_id),
            "selection.route must be null or a valid route identifier"
        );
        Ok(())
    }

    pub(crate) fn native_model(&self) -> &str {
        self.provider.native_model(&self.model)
    }

    pub(crate) fn marker(&self, revision: i64, coverage: Coverage) -> Result<Value> {
        let mut marker = serde_json::to_value(self)?;
        marker["revision"] = revision.into();
        marker["coverage"] = serde_json::to_value(coverage)?;
        Ok(marker)
    }

    pub(crate) fn from_marker(marker: &Value) -> Option<Self> {
        let mut selection = marker.as_object()?.clone();
        selection.remove("revision");
        selection.remove("coverage");
        serde_json::from_value(Value::Object(selection)).ok()
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) enum Disposition {
    Wait,
    Claimed,
    Sending,
    Unknown,
    Accepted,
    Recovering,
    Delivered,
    Skipped,
    Blocked,
    Conflict,
    NotStarted,
    Missing,
}

impl Disposition {
    pub(crate) fn as_str(self) -> &'static str {
        match self {
            Self::Wait => "wait",
            Self::Claimed => "claimed",
            Self::Sending => "sending",
            Self::Unknown => "unknown",
            Self::Accepted => "accepted",
            Self::Recovering => "recovering",
            Self::Delivered => "delivered",
            Self::Skipped => "skipped",
            Self::Blocked => "blocked",
            Self::Conflict => "conflict",
            Self::NotStarted => "notStarted",
            Self::Missing => "missing",
        }
    }

    pub(crate) fn parse(value: &str) -> Result<Self> {
        [
            Self::Wait,
            Self::Claimed,
            Self::Sending,
            Self::Unknown,
            Self::Accepted,
            Self::Recovering,
            Self::Delivered,
            Self::Skipped,
            Self::Blocked,
            Self::Conflict,
            Self::NotStarted,
            Self::Missing,
        ]
        .into_iter()
        .find(|disposition| disposition.as_str() == value)
        .ok_or_else(|| anyhow::anyhow!("unknown input disposition {value}"))
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) enum InputMode {
    Start,
    Steer,
}

impl InputMode {
    pub(crate) fn as_str(self) -> &'static str {
        match self {
            Self::Start => "start",
            Self::Steer => "steer",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) enum IfActive {
    Queue,
    Skip,
    Steer,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) enum Coverage {
    Native,
    Complete,
    Partial,
    Unavailable,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum MemberState {
    Minted,
    Resumable,
}

impl MemberState {
    pub(crate) fn as_str(self) -> &'static str {
        match self {
            Self::Minted => "minted",
            Self::Resumable => "resumable",
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub(crate) struct Chat {
    pub id: String,
    pub cwd: String,
    pub revision: u64,
    pub selection: Option<Selection>,
    pub switched: bool,
    pub position: u64,
    pub target: Option<String>,
}

#[derive(Clone, Debug, PartialEq)]
pub(crate) struct Member {
    pub native: String,
    pub chat: String,
    pub harness: Harness,
    pub model_provider: Option<String>,
    pub state: MemberState,
    pub coverage: u64,
}

#[derive(Clone, Debug, PartialEq)]
pub(crate) struct TimelineTurn {
    pub position: u64,
    pub member: String,
    pub turn: String,
    pub switch: Option<Value>,
}

#[derive(Clone, Debug, PartialEq)]
pub(crate) struct Fork {
    pub position: u64,
    pub note: String,
    pub inside_turn: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub(crate) struct InputRecord {
    pub chat: String,
    pub producer: String,
    pub input_id: String,
    pub fingerprint: String,
    pub disposition: Disposition,
    pub attempt: u32,
    pub revision: Option<u64>,
    pub member: Option<String>,
    pub provider: Option<Harness>,
    pub mode: Option<InputMode>,
    pub turn_id: Option<String>,
    pub reason: Option<String>,
    pub coverage: Option<Coverage>,
    pub through: Option<u64>,
    pub retryable: bool,
    pub access: Option<String>,
    pub account: Option<String>,
    pub selection: Option<Selection>,
}

impl InputRecord {
    pub(crate) fn native_client_id(&self) -> String {
        native_client_id(&self.input_id, self.attempt)
    }
}

pub(crate) fn native_client_id(input_id: &str, attempt: u32) -> String {
    if attempt <= 1 {
        input_id.to_owned()
    } else {
        format!("{input_id}#{attempt}")
    }
}

pub(crate) fn fingerprint(value: &Value) -> String {
    crate::ids::sha256_hex(value.to_string())
}

pub(crate) fn valid_id(id: &str) -> bool {
    !id.trim().is_empty() && id.len() <= MAX_ID_BYTES && !id.chars().any(char::is_control)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn selection_round_trips_the_wire_shape_and_rejects_invalid_fields() {
        let wire = json!({"provider":"claude","model":"opus","effort":"high","route":null,"serviceTier":null,"summary":null});
        let selection: Selection = serde_json::from_value(wire.clone()).unwrap();
        assert_eq!(serde_json::to_value(&selection).unwrap(), wire);
        selection.validate().unwrap();
        let invalid = Selection {
            route: Some("Not A Route".into()),
            ..selection.clone()
        };
        assert!(invalid.validate().is_err());
        assert!(
            serde_json::from_value::<Selection>(json!({"provider":"claude","model":"m","x":1}))
                .is_err()
        );
        let gemini = Selection {
            provider: Harness::Antigravity,
            model: "antigravity/gemini-4-neon".into(),
            ..selection
        };
        assert_eq!(gemini.native_model(), "gemini-4-neon");
    }

    #[test]
    fn fingerprints_ignore_key_order_and_retries_get_distinct_native_ids() {
        assert_eq!(
            fingerprint(&json!({"a":1,"b":[1,2]})),
            fingerprint(&serde_json::from_str("{\"b\":[1,2],\"a\":1}").unwrap())
        );
        assert_eq!(native_client_id("run-1", 1), "run-1");
        assert_eq!(native_client_id("run-1", 2), "run-1#2");
        for disposition in [
            Disposition::NotStarted,
            Disposition::Accepted,
            Disposition::Missing,
        ] {
            assert_eq!(
                Disposition::parse(disposition.as_str()).unwrap(),
                disposition
            );
            assert_eq!(
                serde_json::to_value(disposition).unwrap(),
                json!(disposition.as_str())
            );
        }
    }
}
