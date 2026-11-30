use std::path::PathBuf;

use serde::{Deserialize, Serialize};

pub(crate) const MAX_PROMPT_BYTES: usize = 512 * 1024;
pub(crate) const MAX_RESULT_BYTES: usize = 256 * 1024;
pub(crate) const MAX_JOB_BYTES: u64 = 1024 * 1024;
pub(crate) const MAX_STORE_BYTES: u64 = 512 * 1024 * 1024;
pub(crate) const MAX_UNSETTLED_JOBS: usize = 256;

fn is_zero(value: &u64) -> bool {
    *value == 0
}

#[derive(Clone, Copy, Debug, Deserialize, Serialize, PartialEq, Eq, Hash)]
#[serde(rename_all = "camelCase")]
pub(crate) enum Provider {
    Codex,
    Claude,
    Antigravity,
}

impl Provider {
    pub(crate) fn as_str(self) -> &'static str {
        match self {
            Self::Codex => "codex",
            Self::Claude => "claude",
            Self::Antigravity => "antigravity",
        }
    }
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq, Hash, PartialOrd, Ord)]
#[serde(try_from = "String", into = "String")]
pub(crate) struct JobId(String);

impl JobId {
    pub(crate) fn as_str(&self) -> &str {
        &self.0
    }

    pub(crate) fn initial_input_id(&self) -> String {
        crate::ids::hash_uuid("remotecoder-agent-input", &[self.as_str()])
    }

    pub(crate) fn provider(&self) -> Provider {
        match self.0.split('-').nth(1) {
            Some("codex") => Provider::Codex,
            Some("antigravity") => Provider::Antigravity,
            _ => Provider::Claude,
        }
    }

    pub(crate) fn for_mutation(provider: Provider, mutation_id: &str) -> Result<Self, String> {
        use sha2::{Digest, Sha256};
        if mutation_id.is_empty() || mutation_id.len() > 200 {
            return Err("mutation identity must contain 1–200 bytes".into());
        }
        let digest = Sha256::new()
            .chain_update(b"remotecoder-agent-job\0")
            .chain_update(provider.as_str().as_bytes())
            .chain_update(b"\0")
            .chain_update(mutation_id.as_bytes())
            .finalize();
        let mut time = [0u8; 8];
        time.copy_from_slice(&digest[..8]);
        let mut suffix = [0u8; 4];
        suffix.copy_from_slice(&digest[8..12]);
        Self::try_from(format!(
            "agent-{}-{:019}-{:08x}",
            provider.as_str(),
            u64::from_be_bytes(time) % 10_000_000_000_000_000_000,
            u32::from_be_bytes(suffix)
        ))
    }
}

impl TryFrom<String> for JobId {
    type Error = String;

    fn try_from(value: String) -> Result<Self, Self::Error> {
        let mut parts = value.split('-');
        let valid = parts.next() == Some("agent")
            && matches!(parts.next(), Some("codex" | "claude" | "antigravity"))
            && parts
                .next()
                .is_some_and(|part| part.len() == 19 && part.bytes().all(|b| b.is_ascii_digit()))
            && parts.next().is_some_and(|part| {
                part.len() == 8
                    && part
                        .bytes()
                        .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
            })
            && parts.next().is_none();
        if valid {
            Ok(Self(value))
        } else {
            Err("jobId must be an exact agent run identifier".into())
        }
    }
}

impl From<JobId> for String {
    fn from(value: JobId) -> Self {
        value.0
    }
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq, Hash)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct ConversationIdentity {
    pub provider: Provider,
    pub provider_home: ProviderHome,
    pub thread_id: String,
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq, Hash)]
#[serde(tag = "kind", rename_all = "camelCase", deny_unknown_fields)]
pub(crate) enum ProviderHome {
    Known { path: PathBuf },
    Unknown { reason: String },
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(tag = "kind", rename_all = "camelCase", deny_unknown_fields)]
pub(crate) enum Origin {
    TopLevel,
    RemoteParent {
        host: String,
        conversation: ConversationIdentity,
    },
    Parent {
        conversation: ConversationIdentity,
    },
    Unknown {
        reason: String,
    },
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(tag = "kind", rename_all = "camelCase", deny_unknown_fields)]
pub(crate) enum Recipient {
    None,
    Conversation {
        conversation: ConversationIdentity,
    },
    Remote {
        #[serde(rename = "hostId")]
        host: String,
        incarnation: String,
        conversation: ConversationIdentity,
    },
    Unknown {
        reason: String,
    },
}

impl Origin {
    pub(crate) fn matches_recipient(&self, recipient: &Recipient) -> bool {
        match (self, recipient) {
            (
                Self::Parent {
                    conversation: sender,
                },
                Recipient::Conversation { conversation },
            ) => sender == conversation,
            (
                Self::RemoteParent {
                    host: sender_host,
                    conversation: sender,
                },
                Recipient::Remote {
                    host, conversation, ..
                },
            ) => sender_host == host && sender == conversation,
            _ => false,
        }
    }
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(tag = "kind", rename_all = "camelCase", deny_unknown_fields)]
pub(crate) enum ToolScope {
    Full,
    ReadOnly { root: PathBuf },
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(tag = "provider", rename_all = "camelCase", deny_unknown_fields)]
pub(crate) enum ExecutionSettings {
    Codex {
        model: String,
        #[serde(rename = "modelProvider")]
        model_provider: String,
        effort: String,
        #[serde(rename = "serviceTier")]
        service_tier: Option<String>,
        #[serde(rename = "cyberAccessProgram")]
        cyber_access_program: Option<CyberAccessProgram>,
    },
    Claude {
        model: String,
        effort: Option<String>,
        fast: bool,
    },
    Antigravity {
        model: String,
        effort: Option<String>,
    },
}

#[derive(Clone, Copy, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) enum CyberAccessProgram {
    DaybreakBlue,
}

impl ExecutionSettings {
    pub(crate) fn provider(&self) -> Provider {
        match self {
            Self::Codex { .. } => Provider::Codex,
            Self::Claude { .. } => Provider::Claude,
            Self::Antigravity { .. } => Provider::Antigravity,
        }
    }

    pub(crate) fn model(&self) -> &str {
        match self {
            Self::Codex { model, .. }
            | Self::Claude { model, .. }
            | Self::Antigravity { model, .. } => model,
        }
    }

    pub(crate) fn validate_continuation(&self, next: &Self) -> anyhow::Result<()> {
        use anyhow::{bail, ensure};
        match (self, next) {
            (
                Self::Codex {
                    model_provider: current_provider,
                    ..
                },
                Self::Codex {
                    model_provider,
                    service_tier,
                    ..
                },
            ) => {
                ensure!(
                    current_provider == model_provider,
                    "Continue cannot change the conversation's model provider"
                );
                ensure!(
                    model_provider == "openai" || service_tier.is_none(),
                    "External models have no service tiers"
                );
            }
            (
                Self::Claude {
                    model: current_model,
                    ..
                },
                Self::Claude { model, fast, .. },
            ) => {
                let native = crate::providers::claude::exec::is_native_model;
                ensure!(
                    (native(current_model) && native(model)) || current_model == model,
                    "Continue cannot change the conversation's model provider"
                );
                ensure!(
                    native(model) || !*fast,
                    "External models have no service tiers"
                );
            }
            (
                Self::Antigravity {
                    model: current_model,
                    ..
                },
                Self::Antigravity { model, .. },
            ) => ensure!(
                current_model == model,
                "Continue cannot change the conversation's model"
            ),
            _ => bail!("Continue cannot change provider"),
        }
        Ok(())
    }
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct JobSpec {
    pub prompt: String,
    pub cwd: PathBuf,
    pub settings: ExecutionSettings,
    pub tool_scope: ToolScope,
    pub title: Option<String>,
}

impl JobSpec {
    pub(crate) fn display_title(&self) -> Option<String> {
        self.title.clone().or_else(|| {
            let line = self
                .prompt
                .lines()
                .map(str::trim)
                .find(|line| !line.is_empty())?;
            Some(line.chars().take(120).collect())
        })
    }
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(tag = "kind", rename_all = "camelCase", deny_unknown_fields)]
pub(crate) enum SpecEvidence {
    Known {
        spec: JobSpec,
    },
    Expired {
        cwd: PathBuf,
        settings: ExecutionSettings,
        #[serde(rename = "toolScope")]
        tool_scope: ToolScope,
        title: Option<String>,
    },
    Unknown {
        reason: String,
    },
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct ExecutionBinding {
    pub conversation: ConversationIdentity,
    pub input_id: String,
    pub turn_id: String,
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(tag = "kind", rename_all = "camelCase", deny_unknown_fields)]
pub(crate) enum GitSnapshot {
    Known {
        head: String,
        branch: Option<String>,
        dirty: bool,
    },
    Unknown {
        reason: String,
    },
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct JobResult {
    pub text: String,
    pub truncated: bool,
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(tag = "kind", rename_all = "camelCase", deny_unknown_fields)]
pub(crate) enum ResultEvidence {
    Available { result: JobResult },
    Unavailable { reason: String },
    Expired,
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(tag = "kind", rename_all = "camelCase", deny_unknown_fields)]
pub(crate) enum JobOutcome {
    Completed,
    Failed { reason: String },
    Stopped { effects: EffectEvidence },
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) enum EffectEvidence {
    NotStarted,
    MayHaveRun,
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(tag = "kind", rename_all = "camelCase", deny_unknown_fields)]
pub(crate) enum CompletionPayload {
    Prepared {
        #[serde(rename = "deliveryId")]
        delivery_id: String,
        fingerprint: String,
        text: String,
    },
    HistoricalUnreplayable {
        #[serde(rename = "deliveryId")]
        delivery_id: Option<String>,
        fingerprint: Option<String>,
        reason: String,
    },
    Expired {
        #[serde(rename = "deliveryId")]
        delivery_id: String,
        fingerprint: String,
    },
}

impl CompletionPayload {
    pub(crate) fn delivery_id(&self) -> Option<&str> {
        match self {
            Self::Prepared { delivery_id, .. } | Self::Expired { delivery_id, .. } => {
                Some(delivery_id)
            }
            Self::HistoricalUnreplayable { delivery_id, .. } => delivery_id.as_deref(),
        }
    }
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(tag = "kind", rename_all = "camelCase", deny_unknown_fields)]
pub(crate) enum DeliveryState {
    Pending,
    Sending { attempt: u32 },
    Submitted { route: String },
    Accepted { receipt: String },
    Recorded { receipt: String },
    Uncertain { reason: String },
    Blocked { reason: String },
    Unreachable { reason: String },
    Dismissed { reason: String },
    Failed { reason: String },
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(tag = "kind", rename_all = "camelCase", deny_unknown_fields)]
pub(crate) enum Completion {
    NotRequired,
    Required {
        payload: CompletionPayload,
        delivery: DeliveryState,
    },
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct Terminal {
    pub at_ms: Option<i64>,
    pub execution: Option<ExecutionBinding>,
    pub git: GitSnapshot,
    pub outcome: JobOutcome,
    pub result: ResultEvidence,
    pub completion: Completion,
    pub cleanup: CleanupState,
}

#[derive(Clone, Copy, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) enum CleanupState {
    Pending,
    Complete,
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct JobNotice {
    pub at_ms: Option<i64>,
    pub payload: CompletionPayload,
    pub delivery: DeliveryState,
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(tag = "kind", rename_all = "camelCase", deny_unknown_fields)]
pub(crate) enum ExecutionState {
    Admitted,
    WaitingForProvider {
        provider: Provider,
    },
    Bound {
        conversation: ConversationIdentity,
    },
    Dispatching {
        conversation: ConversationIdentity,
        #[serde(rename = "inputId")]
        input_id: String,
    },
    Running {
        binding: ExecutionBinding,
    },
    RetryWaiting {
        binding: ExecutionBinding,
        #[serde(rename = "retryAtMs")]
        retry_at_ms: i64,
    },
    Recovering {
        binding: ExecutionBinding,
        #[serde(rename = "recoveryInputId")]
        recovery_input_id: Option<String>,
    },
    Unknown {
        conversation: Option<ConversationIdentity>,
        binding: Option<ExecutionBinding>,
        reason: String,
    },
    Terminal {
        terminal: Terminal,
    },
}

impl ExecutionState {
    pub(crate) fn state(&self) -> crate::agents::State {
        match self {
            Self::Admitted
            | Self::WaitingForProvider { .. }
            | Self::Bound { .. }
            | Self::RetryWaiting { .. } => crate::agents::State::Waiting,
            Self::Running { .. } | Self::Recovering { .. } => crate::agents::State::Working,
            Self::Dispatching { .. } | Self::Unknown { .. } => crate::agents::State::Unknown,
            Self::Terminal { terminal } => match terminal.outcome {
                JobOutcome::Completed => crate::agents::State::Completed,
                JobOutcome::Failed { .. } => crate::agents::State::Failed,
                JobOutcome::Stopped { .. } => crate::agents::State::Interrupted,
            },
        }
    }

    pub(crate) fn binding(&self) -> Option<&ExecutionBinding> {
        match self {
            Self::Running { binding }
            | Self::Recovering { binding, .. }
            | Self::RetryWaiting { binding, .. } => Some(binding),
            Self::Unknown { binding, .. } => binding.as_ref(),
            Self::Terminal { terminal } => terminal.execution.as_ref(),
            _ => None,
        }
    }

    pub(crate) fn conversation(&self) -> Option<&ConversationIdentity> {
        match self {
            Self::Bound { conversation } | Self::Dispatching { conversation, .. } => {
                Some(conversation)
            }
            Self::Unknown { conversation, .. } => conversation.as_ref(),
            _ => self.binding().map(|binding| &binding.conversation),
        }
    }
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(tag = "kind", rename_all = "camelCase", deny_unknown_fields)]
pub(crate) enum StopState {
    NotRequested,
    Requested {
        #[serde(rename = "mutationId")]
        mutation_id: String,
        #[serde(rename = "atMs")]
        at_ms: i64,
    },
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct ProviderRetry {
    pub binding: ExecutionBinding,
    pub outcome: JobOutcome,
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(tag = "kind", rename_all = "camelCase", deny_unknown_fields)]
pub(crate) enum Attention {
    Pending { reason: String },
    Surfaced { reason: String },
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct JobRecord {
    pub job_id: JobId,
    pub agent_id: String,
    pub request_fingerprint: Option<String>,
    pub created_at_ms: Option<i64>,
    pub updated_at_ms: i64,
    pub revision: u64,
    pub previous_job_id: Option<JobId>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub provider_retries: Vec<ProviderRetry>,
    pub source: JobSource,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub admitted_membership: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub remote_fingerprint: Option<String>,
    #[serde(default, skip_serializing_if = "is_zero")]
    pub parent_revision: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub initial_parent: Option<crate::wire::cluster::AgentAddress>,
    pub admission_origin: Option<Origin>,
    pub unconfirmed_result: Option<JobResult>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub attention: Option<Attention>,
    pub notices: Vec<JobNotice>,
    pub spec: SpecEvidence,
    pub recipient: Recipient,
    pub execution: ExecutionState,
    pub stop: StopState,
}

impl JobRecord {
    pub(crate) fn current_input_id(&self) -> String {
        if self.provider_retries.is_empty() {
            self.initial_input_id()
        } else {
            crate::ids::hash_uuid(
                "remotecoder-agent-retry",
                &[
                    self.job_id.as_str(),
                    &self.provider_retries.len().to_string(),
                ],
            )
        }
    }

    pub(crate) fn initial_input_id(&self) -> String {
        self.job_id.initial_input_id()
    }
}

#[derive(Clone, Copy, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) enum JobSource {
    Runtime,
    Imported,
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(tag = "kind", rename_all = "camelCase", deny_unknown_fields)]
pub(crate) enum ConversationBinding {
    Known { conversation: ConversationIdentity },
    Unknown { reason: String },
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct AgentRecord {
    pub agent_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent: Option<crate::wire::cluster::AgentAddress>,
    #[serde(default, skip_serializing_if = "is_zero")]
    pub parent_revision: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent_recipient: Option<Recipient>,
    pub conversation: ConversationBinding,
    pub origin: Origin,
    pub tool_scope: Option<ToolScope>,
    pub origin_job_id: Option<JobId>,
    pub latest_job_id: Option<JobId>,
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct ImportedUncertainty {
    pub evidence_id: String,
    pub source_run_id: String,
    pub provider: Option<Provider>,
    pub provider_home: Option<PathBuf>,
    pub thread_id: String,
    pub parent_home: Option<PathBuf>,
    pub parent_thread_id: Option<String>,
    pub latest_possible_creation_ms: Option<i64>,
    pub reason: String,
}

pub(crate) enum Inspection {
    Prepared,
    PreparedRecovery {
        recovery_input_id: String,
    },
    RetryableInput {
        conversation: ConversationIdentity,
        input_id: String,
    },
    Running {
        binding: ExecutionBinding,
    },
    Recoverable {
        binding: ExecutionBinding,
    },
    Pending {
        reason: String,
    },
    Unknown {
        reason: String,
    },
    TransientFailure {
        binding: ExecutionBinding,
        reason: String,
    },
    Finished {
        binding: Option<ExecutionBinding>,
        outcome: JobOutcome,
        result: ResultEvidence,
    },
}

#[cfg(test)]
mod display_title_tests {
    use super::*;

    fn spec(prompt: &str, title: Option<&str>) -> JobSpec {
        JobSpec {
            prompt: prompt.into(),
            cwd: "/tmp".into(),
            settings: ExecutionSettings::Codex {
                model: "gpt-6.1-sol".into(),
                model_provider: "openai".into(),
                effort: "medium".into(),
                service_tier: None,
                cyber_access_program: None,
            },
            tool_scope: ToolScope::Full,
            title: title.map(str::to_owned),
        }
    }

    #[test]
    fn an_untitled_job_is_named_by_its_first_prompt_line() {
        assert_eq!(
            spec("\n  Review the branch  \nDetails follow", None).display_title(),
            Some("Review the branch".into())
        );
        assert_eq!(
            spec(&"x".repeat(300), None)
                .display_title()
                .map(|title| title.chars().count()),
            Some(120)
        );
        assert_eq!(
            spec("Prompt", Some("Reviewer")).display_title(),
            Some("Reviewer".into())
        );
        assert_eq!(spec(" \n ", None).display_title(), None);
    }
}

#[cfg(test)]
mod provider_tests {
    use super::*;

    #[test]
    fn a_job_id_names_its_provider_and_antigravity_settings_keep_their_stored_shape() {
        for provider in [Provider::Codex, Provider::Claude, Provider::Antigravity] {
            let id = JobId::for_mutation(provider, "fixture").unwrap();
            assert_eq!(id.provider(), provider);
            assert_eq!(JobId::try_from(id.as_str().to_owned()).unwrap(), id);
        }
        assert!(JobId::try_from("agent-gemini-0000000000000000001-00000000".to_owned()).is_err());
        let stored = serde_json::json!({"provider": "antigravity", "model": "gemini-4-neon", "effort": "high"});
        let settings: ExecutionSettings = serde_json::from_value(stored.clone()).unwrap();
        assert_eq!(settings.provider(), Provider::Antigravity);
        assert_eq!(serde_json::to_value(&settings).unwrap(), stored);
    }
}
