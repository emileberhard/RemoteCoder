use serde::{Deserialize, Serialize};

use crate::providers::Provider;

pub(crate) const DEFAULT_CODEX: &str = "default-codex";
pub(crate) const DEFAULT_CLAUDE: &str = "default-claude";

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Identity {
    pub key: String,
    pub email: Option<String>,
    pub workspace: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct UsageWindow {
    pub id: String,
    pub label: String,
    pub duration_minutes: Option<i64>,
    pub used_percent: f64,
    pub resets_at: Option<f64>,
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub observed_at: Option<f64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct AccountSnapshot {
    pub id: String,
    pub provider: Provider,
    pub label: String,
    pub enabled: bool,
    pub generation: u64,
    pub is_default: bool,
    pub identity: Option<Identity>,
    pub plan: Option<String>,
    pub state: AccountState,
    pub windows: Vec<UsageWindow>,
    #[serde(default)]
    pub resets: Option<super::resets::ResetSnapshot>,
    pub observed_at: Option<f64>,
    pub stale: bool,
    pub error: Option<String>,
    pub active_turns: usize,
    #[serde(default)]
    pub incoming_call_routing_id: Option<String>,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) enum AccountState {
    Ready,
    AuthenticationRequired,
    IdentityMismatch,
    Unavailable,
    Disabled,
}
