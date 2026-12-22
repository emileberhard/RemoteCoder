mod automations;
mod cluster;
mod models;
pub(crate) mod native_parent;
pub(crate) mod sessions;
mod transport;
mod waits;

use std::io::Read;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use anyhow::{Context, Result, bail, ensure};
use clap::{Args, Subcommand};
use serde::Serialize;
use serde::de::DeserializeOwned;
use serde_json::{Value, json};

use super::conversation::conversation_from_header;
use super::envelope::{self, Sender};
use super::jobs::model::{
    ConversationBinding, ConversationIdentity, ExecutionSettings, ExecutionState, JobId, JobRecord,
    JobSpec, Provider, ProviderHome, SpecEvidence, ToolScope,
};
use crate::config::{ConfigSources, GatewayEndpoint, HostPaths};
use crate::wire::agent_jobs::*;

const SCOPED_SOCKET_ENV: &str = "RC_AGENT_JOB_SOCKET";
const MAX_INVENTORY_PAGES: usize = 50;
const MAX_SEARCH_PAGES: usize = 1_000;
const SERVICE_TIERS: [&str; 4] = ["standard", "fast", "flex", "ultrafast"];

#[derive(Clone, Debug, Subcommand)]
pub(crate) enum AgentCommand {
    #[command(
        about = "Start a command and return immediately. End your turn to resume on completion"
    )]
    Wait {
        #[arg(last = true, required = true)]
        command: Vec<std::ffi::OsString>,
    },
    #[command(hide = true)]
    WaitRunner {
        #[arg(last = true, required = true)]
        command: Vec<std::ffi::OsString>,
    },
    #[command(
        about = "Inspect this chat's detached commands or cancel a wake without killing the command"
    )]
    Waits {
        #[arg(long)]
        cancel: Option<String>,
    },
    #[command(
        about = "Manage gateway membership and inspect available hosts",
        after_help = "  agent cluster --help"
    )]
    Cluster {
        #[command(subcommand)]
        command: cluster::ClusterCommand,
    },
    #[command(
        about = "Change the relationship and callback destination for an agent",
        after_help = "  agent set-parent AGENT current"
    )]
    SetParent {
        agent: String,
        parent: String,
        #[command(flatten)]
        caller: CallerArgs,
    },
    #[command(
        about = "Start a delegated job or explicitly resume its conversation, including after Stop",
        after_help = "  agent spawn codex MODEL \"Review the change\" --cwd /repo\n  agent spawn --resume HOST:JOB \"Check the fix\"\n\nSupply a plain prompt. A terminal result returns automatically to the recorded recipient. Resume preserves the directory, title and recipient. Use message for ordinary steering."
    )]
    Spawn(SpawnArgs),
    #[command(
        about = "Inspect jobs, results and delivery independently across hosts",
        after_help = "  agent list --active --json\n  agent list HOST:JOB --json\n\nAn unknown execution needs inspection. Starting a duplicate can repeat effects."
    )]
    List(ListArgs),
    #[command(
        about = "Inspect the saved state of one exact job",
        after_help = "  agent read HOST:JOB --json"
    )]
    Read {
        target: String,
        #[command(flatten)]
        caller: CallerArgs,
    },
    #[command(
        about = "Send plain text with verified caller identity or format an envelope for a native tool",
        after_help = "  agent message HOST:JOB \"Check the change\" --json\n  agent message parent \"Ready\"\n\nAn agent ID selects its latest job. A superseded job ID refuses (exit 8). Running work receives input. Completed or failed work continues in the same conversation. Stopped work requires explicit resume. The gateway wraps agent messages. Inspect receipt before any retry."
    )]
    Message(MessageArgs),
    #[command(
        about = "Stop a job durably or interrupt the running turn of an exact thread",
        after_help = "  agent stop HOST:JOB\n\nInspect the result. A recorded Stop can precede provider interruption."
    )]
    Stop {
        target: String,
        #[arg(
            long,
            help = "Address the owning gateway. Must agree with any HOST:ID prefix"
        )]
        host: Option<String>,
        #[arg(long, help = "Stable request identity for an identical retry")]
        mutation_id: Option<String>,
    },
    #[command(
        about = "Settle an unwanted delivery obligation while retaining the outcome",
        after_help = "  agent dismiss JOB \"Read directly\""
    )]
    Dismiss {
        target: String,
        reason: String,
        #[arg(long, help = "Stable request identity for an identical retry")]
        mutation_id: Option<String>,
    },
    #[command(
        about = "Rename the current conversation",
        after_help = "  agent set-title \"Review\""
    )]
    SetTitle {
        title: String,
        #[arg(long, help = "Stable request identity for an identical retry")]
        mutation_id: Option<String>,
        #[command(flatten)]
        caller: CallerArgs,
    },
    #[command(
        about = "Capture verified caller identity before detaching work",
        after_help = "  agent capture --json\n\nPass contextId with --caller-context. The owner must remain valid. Environment variables cannot establish identity."
    )]
    Capture,
    #[command(
        about = "Inspect a message attempt by delivery ID",
        after_help = "  agent receipt DELIVERY_ID --json\n\nPending and uncertain states do not prove failure. Acceptance does not imply consumption. Never resend acknowledged work. For a lost acknowledgement reuse the same ID, sender, target and text."
    )]
    Receipt { delivery_id: String },
    #[command(
        about = "Run the native Claude parent inbox",
        after_help = "  agent native-parent --help"
    )]
    NativeParent,
    #[command(
        about = "Read canonical history for a job or exact thread",
        after_help = "  agent items HOST:THREAD --json\n  agent items THREAD --item ITEM_ID\n  agent items THREAD --search TEXT --limit 5"
    )]
    Items {
        target: String,
        #[command(flatten)]
        filter: ItemFilter,
        #[arg(
            long,
            help = "Address the owning gateway. Must agree with any HOST:ID prefix"
        )]
        host: Option<String>,
    },
}

#[derive(Clone, Debug, Default, Args)]
pub(crate) struct ItemFilter {
    #[arg(long, value_name = "ITEM_ID", help = "Return only this item, in full")]
    item: Option<String>,
    #[arg(
        long,
        value_name = "TEXT",
        conflicts_with = "item",
        help = "Return only items containing this text, ignoring case"
    )]
    search: Option<String>,
    #[arg(
        long,
        value_name = "COUNT",
        conflicts_with = "item",
        help = "Return only the newest COUNT items (default: 20 with --search, otherwise all)"
    )]
    limit: Option<std::num::NonZeroUsize>,
}

impl ItemFilter {
    fn wanted(&self) -> Option<usize> {
        match (&self.item, &self.search) {
            (Some(_), _) => Some(1),
            (None, Some(_)) => Some(self.limit.map_or(20, usize::from)),
            (None, None) => self.limit.map(usize::from),
        }
    }

    fn matches(&self, item: &Value) -> bool {
        if let Some(id) = &self.item {
            return item["id"] == *id;
        }
        self.search
            .as_ref()
            .is_none_or(|text| contains_text(item, &text.to_lowercase()))
    }
}

fn contains_text(value: &Value, wanted: &str) -> bool {
    match value {
        Value::String(text) => text.to_lowercase().contains(wanted),
        Value::Array(values) => values.iter().any(|value| contains_text(value, wanted)),
        Value::Object(fields) => fields.values().any(|value| contains_text(value, wanted)),
        _ => false,
    }
}

#[derive(Clone, Debug, Args)]
pub(crate) struct CallerArgs {
    #[arg(
        long,
        help = "Address the owning gateway. Must agree with any HOST:ID prefix"
    )]
    host: Option<String>,
    #[arg(
        long,
        conflicts_with = "caller_context",
        help = "Explicit operator action without agent attribution"
    )]
    operator: bool,
    #[arg(
        long,
        conflicts_with = "operator",
        help = "Use a handle from agent capture"
    )]
    caller_context: Option<String>,
}

#[derive(Clone, Debug, Args)]
pub(crate) struct SpawnArgs {
    #[arg(help = "Provider for a new job, or prompt with --resume. Use - for stdin prompts")]
    provider_or_prompt: String,
    model: Option<String>,
    prompt: Option<String>,
    #[arg(
        long,
        help = "Continue the exact job conversation with one prompt argument"
    )]
    resume: Option<String>,
    #[arg(long = "model", help = "Override the model when resuming")]
    model_override: Option<String>,
    #[arg(
        long,
        help = "Request a reasoning level supported by the selected model"
    )]
    effort: Option<String>,
    #[arg(long, help = "Select a Gemini route at creation")]
    route: Option<String>,
    #[arg(long, value_parser = SERVICE_TIERS, help = "Select a provider service tier")]
    service_tier: Option<String>,
    #[arg(long, conflicts_with = "service_tier", help = "Request fast service")]
    fast: bool,
    #[arg(
        long,
        conflicts_with = "resume",
        help = "Override the low Codex usage refusal for a new job"
    )]
    despite_low_usage: bool,
    #[arg(long, help = "Working directory on the executing host")]
    cwd: Option<PathBuf>,
    #[arg(long, help = "Initial conversation title")]
    title: Option<String>,
    #[arg(long, help = "Stable job identity for an identical retry")]
    job_id: Option<String>,
    #[command(flatten)]
    caller: CallerArgs,
}

#[derive(Clone, Debug, Args)]
pub(crate) struct ListArgs {
    #[arg(
        long,
        help = "Address the owning gateway. Must agree with any HOST:ID prefix"
    )]
    host: Option<String>,
    #[arg(long, help = "Limit inventory to this host")]
    local: bool,
    #[arg(long, help = "Read the next page from a previous result")]
    cursor: Option<String>,
    target: Option<String>,
    #[arg(long, help = "List active jobs only")]
    active: bool,
    #[arg(long, value_parser = ["codex", "claude"], help = "Restrict inventory to a provider")]
    provider: Option<String>,
    #[arg(long, help = "Read automation runs")]
    automations: bool,
    #[arg(long, default_value_t = 20, value_parser = clap::value_parser!(u32).range(1..=10000), help = "Maximum records to return")]
    last: u32,
}

#[derive(Clone, Debug, Args)]
pub(crate) struct MessageArgs {
    target: String,
    #[arg(help = "Plain text or - for stdin")]
    text: String,
    #[arg(long, help = "Stable message ID for an identical retry")]
    delivery_id: Option<String>,
    #[arg(long, help = "Print XML for a native route without sending")]
    format_only: bool,
    #[arg(long, requires_all = ["reply_tool", "reply_target", "format_only"], help = "Exact native harness identity for formatting only")]
    sender_id: Option<String>,
    #[arg(long, requires_all = ["sender_id", "reply_target", "format_only"], help = "Native tool used to reply")]
    reply_tool: Option<String>,
    #[arg(long, requires_all = ["sender_id", "reply_tool", "format_only"], help = "Exact native return address")]
    reply_target: Option<String>,
    #[command(flatten)]
    caller: CallerArgs,
}

struct Endpoint {
    local: GatewayEndpoint,
    host: Option<String>,
}

#[derive(Debug)]
struct RpcFailure(Value);

impl std::fmt::Display for RpcFailure {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(self.0["message"].as_str().unwrap_or("Agent request failed"))
    }
}

impl std::error::Error for RpcFailure {}

#[derive(Debug)]
struct RequestIdentity(String);

impl std::fmt::Display for RequestIdentity {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(formatter, "request {}", self.0)
    }
}

async fn admission<P: Serialize>(
    endpoint: &Endpoint,
    method: &str,
    job_id: JobId,
    params: P,
) -> Result<Value> {
    let admitted: AdmissionReceipt = rpc(endpoint, method, params)
        .await
        .context(RequestIdentity(job_id.as_str().to_owned()))?;
    Ok(serde_json::to_value(admitted)?)
}

fn response_value(response: Value) -> Result<Value> {
    if let Some(error) = response.get("error") {
        return Err(RpcFailure(error.clone()).into());
    }
    response
        .get("result")
        .cloned()
        .context("Agent route returned no result")
}

async fn rpc<P: Serialize, R: DeserializeOwned>(
    endpoint: &Endpoint,
    method: &str,
    params: P,
) -> Result<R> {
    let params = serde_json::to_value(params)?;
    let response = if let Some(host) = &endpoint.host
        && !method.starts_with("agent/context/")
    {
        let caller = params
            .get("caller")
            .cloned()
            .unwrap_or(json!({"kind":"operator"}));
        transport::call(
            &endpoint.local,
            "agent/cluster/dispatch",
            json!({"host":host,"method":method,"request":params,"caller":caller}),
        )
        .await?
    } else {
        transport::call(&endpoint.local, method, params).await?
    };
    Ok(serde_json::from_value(response_value(response)?)?)
}

pub(crate) async fn report_git(directory: PathBuf, checkout: bool) -> Result<Value> {
    scoped(ScopedRequest::GitChange {
        directory,
        checkout,
    })
    .await
}

async fn scoped(request: ScopedRequest) -> Result<Value> {
    let root = HostPaths::from_env()?.state("agent-jobs/v1");
    let legacy_target = crate::agents::jobs::routes::scoped_socket(&root);
    let path = std::env::var_os(SCOPED_SOCKET_ENV)
        .unwrap_or_else(|| legacy_target.clone().into_os_string());
    response_value(transport::scoped(Path::new(&path), &legacy_target, &request).await?)
}

async fn mutation<P: Serialize>(
    endpoint: &Endpoint,
    method: &str,
    request_id: String,
    params: P,
) -> Result<Value> {
    rpc(endpoint, method, params)
        .await
        .context(RequestIdentity(request_id))
}

async fn scoped_mutation(request_id: String, request: ScopedRequest) -> Result<Value> {
    scoped(request).await.context(RequestIdentity(request_id))
}

fn use_scoped(caller: &CallerArgs) -> bool {
    !caller.operator
        && caller.caller_context.is_none()
        && std::env::var_os(SCOPED_SOCKET_ENV).is_some()
}

fn endpoint(env_file: Option<&Path>) -> Result<Endpoint> {
    let default_file = HostPaths::from_env()?.state("codex-gateway.env");
    let env_file = env_file.or_else(|| default_file.exists().then_some(default_file.as_path()));
    Ok(Endpoint {
        local: GatewayEndpoint::load(&ConfigSources::load(env_file)?)?,
        host: None,
    })
}

#[cfg(target_os = "linux")]
async fn capture(_endpoint: &Endpoint) -> Result<CapturedContext> {
    serde_json::from_value(scoped(ScopedRequest::Capture {}).await?)
        .context("Cannot decode the kernel-proven caller context")
}

#[cfg(not(target_os = "linux"))]
async fn capture(endpoint: &Endpoint) -> Result<CapturedContext> {
    let pid = std::process::id();
    let identity = crate::platform::process::identify_instance(i32::try_from(pid)?)?
        .context("The caller process no longer has a verifiable identity")?;
    rpc(endpoint, "agent/context/capture", CaptureParams { pid, birth: identity.birth })
        .await.context("Cannot prove the calling agent; capture context before detaching, pass --caller-context explicitly, or select --operator for deliberate standalone work")
}

async fn caller(endpoint: &Endpoint, arguments: &CallerArgs) -> Result<Caller> {
    if arguments.operator {
        return Ok(Caller::Operator);
    }
    let context_id = match &arguments.caller_context {
        Some(context_id) => {
            ensure!(
                !context_id.trim().is_empty(),
                "Caller context must not be empty"
            );
            context_id.clone()
        }
        None => capture(endpoint).await?.context_id,
    };
    Ok(Caller::Captured { context_id })
}

fn text(argument: &str) -> Result<String> {
    let text = if argument == "-" {
        let mut text = String::new();
        std::io::stdin()
            .take(super::jobs::model::MAX_PROMPT_BYTES as u64 + 1)
            .read_to_string(&mut text)?;
        text
    } else {
        argument.to_owned()
    };
    ensure!(!text.trim().is_empty(), "Text must not be empty");
    ensure!(
        text.len() <= super::jobs::model::MAX_PROMPT_BYTES,
        "Inline text exceeds 512 KiB; provide a file path for the agent to read"
    );
    Ok(text)
}

fn new_job_id(provider: Provider, supplied: Option<String>) -> Result<JobId> {
    let value = if let Some(supplied) = supplied {
        supplied
    } else {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .context("System clock precedes the Unix epoch")?
            .as_nanos();
        let suffix = crate::ids::new_session_uuid().replace('-', "");
        format!("agent-{}-{nanos}-{}", provider.as_str(), &suffix[..8])
    };
    JobId::try_from(value).map_err(anyhow::Error::msg)
}

async fn model_catalog(endpoint: &Endpoint) -> Result<Vec<models::Model>> {
    let mut cursor = Value::Null;
    let mut models = Vec::new();
    for _ in 0..MAX_INVENTORY_PAGES {
        let page: Value = rpc(
            endpoint,
            "model/list",
            json!({"cursor":cursor,"limit":100,"includeHidden":true}),
        )
        .await?;
        models.extend(serde_json::from_value::<Vec<models::Model>>(
            page["data"].clone(),
        )?);
        cursor = page["nextCursor"].clone();
        if cursor.is_null() {
            return Ok(models);
        }
    }
    bail!("Model inventory exceeded its page limit")
}

async fn settings(
    endpoint: &Endpoint,
    provider: Provider,
    model: &str,
    effort: Option<&str>,
    tier: Option<&str>,
) -> Result<ExecutionSettings> {
    match provider {
        Provider::Codex => models::codex(model, effort, tier, &model_catalog(endpoint).await?),
        Provider::Claude if models::is_claude_alias(model) => {
            models::claude(model, effort, tier, &[])
        }
        Provider::Claude => models::claude(model, effort, tier, &model_catalog(endpoint).await?),
        Provider::Antigravity => models::antigravity(model, effort, tier),
    }
}

async fn resolve(endpoint: &Endpoint, target: &str) -> Result<JobId> {
    if let Ok(id) = JobId::try_from(target.to_owned()) {
        return Ok(id);
    }
    let resolved: Value = rpc(
        endpoint,
        "agent/cluster/resolve",
        json!({"target":target,"local":true}),
    )
    .await?;
    JobId::try_from(
        resolved["jobId"]
            .as_str()
            .context("target has no job identity")?
            .to_owned(),
    )
    .map_err(anyhow::Error::msg)
}

async fn read(endpoint: &Endpoint, target: &str) -> Result<JobView> {
    rpc(
        endpoint,
        "agent/jobs/read",
        ReadParams {
            job_id: resolve(endpoint, target).await?,
        },
    )
    .await
}

fn lifecycle(mut value: Value) -> Result<Value> {
    if let Some(rows) = value.get_mut("agents").and_then(Value::as_array_mut) {
        for row in rows {
            *row = lifecycle(std::mem::take(row))?;
        }
        return Ok(value);
    }
    if let Some(record) = value.get("job") {
        let job: JobRecord = serde_json::from_value(record.clone())?;
        let (result, delivery) = match &job.execution {
            ExecutionState::Terminal { terminal } => {
                let delivery = match &terminal.completion {
                    super::jobs::model::Completion::Required { delivery, .. } => {
                        serde_json::to_value(delivery)?
                    }
                    super::jobs::model::Completion::NotRequired => Value::Null,
                };
                (serde_json::to_value(&terminal.result)?, delivery)
            }
            _ => (json!({"kind":"pending"}), Value::Null),
        };
        value["jobId"] = json!(job.job_id);
        value["agentId"] = json!(job.agent_id);
        value["latestJobId"] = value["agent"]["latestJobId"].clone();
        value["run_id"] = json!(job.job_id);
        value["agent_id"] = json!(job.agent_id);
        value["previous_run_id"] = json!(job.previous_job_id);
        value["provider_session_id"] = json!(
            job.execution
                .conversation()
                .map(|conversation| &conversation.thread_id)
        );
        value["recipient"] = json!(job.recipient);
        value["attention"] = json!(job.attention);
        if value.get("parent").is_none() {
            value["parent"] = json!(job.initial_parent);
        }
        if let Some(owner) = value["ownerHostId"].as_str() {
            value["address"] = json!(format!("{owner}:{}", job.job_id.as_str()));
        }
        value["status"] = json!(job.execution.state());
        value["resultText"] = result["result"]["text"].clone();
        value["result"] = result;
        value["delivery"] = delivery;
        value["detailsLoaded"] = json!(true);
    } else {
        value["jobId"] = value["run_id"].clone();
        value["agentId"] = value["agent_id"].clone();
        value["latestJobId"] = Value::Null;
        value["resultText"] = Value::Null;
        value["result"] = json!({"kind":"notLoaded"});
        value["delivery"] = Value::Null;
        value["attention"] = Value::Null;
        value["detailsLoaded"] = json!(false);
    }
    Ok(value)
}

async fn spawn(endpoint: &Endpoint, arguments: SpawnArgs) -> Result<Value> {
    let caller = caller(endpoint, &arguments.caller).await?;
    let tier = if arguments.fast {
        Some("fast")
    } else {
        arguments.service_tier.as_deref()
    };
    if let Some(target) = &arguments.resume {
        continuation_arguments(&arguments)?;
        let mut source = read(endpoint, target).await?;
        if let Some(agent) = &source.agent
            && agent.agent_id == *target
        {
            let latest = agent
                .latest_job_id
                .clone()
                .context("Conversation latest job is unresolved; use an exact run ID")?;
            if latest != source.job.job_id {
                source = rpc(endpoint, "agent/jobs/read", ReadParams { job_id: latest }).await?;
            }
        }
        let historical;
        let original_settings = match &source.job.spec {
            SpecEvidence::Known { spec } => &spec.settings,
            SpecEvidence::Expired { settings, .. } => settings,
            SpecEvidence::Unknown { .. } => {
                let agent = source
                    .agent
                    .as_ref()
                    .context("Historical agent identity is unresolved")?;
                let ConversationBinding::Known { conversation } = &agent.conversation else {
                    bail!("Historical provider conversation is unresolved");
                };
                ensure!(
                    conversation.provider == Provider::Claude,
                    "Historical Codex execution settings are unresolved"
                );
                let response: Value = rpc(
                    endpoint,
                    "thread/read",
                    json!({"threadId":conversation.thread_id,"includeTurns":false}),
                )
                .await?;
                ensure!(
                    conversation_from_header(&response["thread"])? == *conversation,
                    "Provider history resolved a different conversation or home"
                );
                historical = ExecutionSettings::Claude {
                    model: response["thread"]["model"]
                        .as_str()
                        .context("Historical model is unknown")?
                        .to_owned(),
                    effort: response["thread"]["reasoningEffort"]
                        .as_str()
                        .map(str::to_owned),
                    fast: false,
                };
                &historical
            }
        };
        let catalog = if (arguments.model_override.is_some()
            || arguments.effort.is_some()
            || tier.is_some())
            && needs_catalog_for_continue(original_settings, arguments.model_override.as_deref())
        {
            model_catalog(endpoint).await?
        } else {
            Vec::new()
        };
        let settings = continue_settings(
            original_settings,
            arguments.model_override.as_deref(),
            arguments.effort.as_deref(),
            tier,
            &catalog,
        )?;
        let params = ContinueParams {
            job_id: new_job_id(original_settings.provider(), arguments.job_id)?,
            agent_id: source.job.agent_id,
            prompt: text(&arguments.provider_or_prompt)?,
            settings,
            expected_previous_job_id: Some(source.job.job_id),
            intent: ContinueIntent::Explicit,
            recipient: ContinueRecipient::Current,
            caller,
        };
        return admission(
            endpoint,
            "agent/jobs/continue",
            params.job_id.clone(),
            params,
        )
        .await;
    }
    ensure!(
        arguments.model_override.is_none(),
        "Use the positional model for a fresh agent"
    );
    let provider = match arguments.provider_or_prompt.as_str() {
        "codex" => Provider::Codex,
        "claude" => Provider::Claude,
        "antigravity" => Provider::Antigravity,
        _ => bail!("Provider must be codex, claude or antigravity"),
    };
    let model = arguments.model.context("A fresh agent requires a model")?;
    let prompt = text(
        &arguments
            .prompt
            .context("A fresh agent requires a prompt")?,
    )?;
    let requested_cwd = arguments.cwd.unwrap_or(std::env::current_dir()?);
    let cwd = if endpoint.host.is_some() {
        ensure!(
            requested_cwd.is_absolute(),
            "remote --cwd must be an absolute path on the target host"
        );
        requested_cwd
    } else {
        let cwd = requested_cwd.canonicalize()?;
        ensure!(cwd.is_dir(), "Working directory must be a directory");
        cwd
    };
    let mut selected = settings(
        endpoint,
        provider,
        &model,
        arguments.effort.as_deref(),
        tier,
    )
    .await?;
    if let Some(route) = &arguments.route {
        select_gemini_route(&mut selected, route)?;
    }
    if matches!(&selected, ExecutionSettings::Codex { model_provider, .. } if model_provider == "openai")
        && !arguments.despite_low_usage
    {
        refuse_low_codex_usage(endpoint).await?;
    }
    let params = StartParams {
        job_id: new_job_id(provider, arguments.job_id)?,
        spec: JobSpec {
            prompt,
            cwd,
            settings: selected,
            tool_scope: ToolScope::Full,
            title: arguments.title,
        },
        caller,
    };
    admission(endpoint, "agent/jobs/start", params.job_id.clone(), params).await
}

async fn refuse_low_codex_usage(endpoint: &Endpoint) -> Result<()> {
    let windows = match codex_subscription_usage(&endpoint.local).await {
        Ok(windows) => windows,
        Err(error) => {
            eprintln!("Codex usage is unknown, so the low-usage check was skipped: {error:#}");
            return Ok(());
        }
    };
    match low_codex_usage_refusal(&windows, crate::time::unix_seconds()) {
        Some(refusal) => Err(RpcFailure(refusal).into()),
        None => Ok(()),
    }
}

async fn codex_subscription_usage(
    local: &GatewayEndpoint,
) -> Result<Vec<crate::accounts::types::UsageWindow>> {
    #[derive(serde::Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Directory {
        codex_accounts: Vec<Account>,
    }
    #[derive(serde::Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Account {
        credential: String,
        observed_at: Option<f64>,
        windows: Vec<crate::accounts::types::UsageWindow>,
    }

    let (status, body) = transport::get(local, "claude/accounts").await?;
    let accounts = if body["error"]["code"] == "account_management_unavailable" {
        Vec::new()
    } else {
        ensure!(
            status.is_success(),
            "the account directory answered {status}"
        );
        serde_json::from_value::<Directory>(body)?.codex_accounts
    };
    if accounts.is_empty() {
        let local = Endpoint {
            local: local.clone(),
            host: None,
        };
        let limits = rpc::<_, Value>(&local, "account/rateLimits/read", json!({})).await?;
        return crate::accounts::codex_usage_windows(&limits);
    }
    let usable = accounts
        .into_iter()
        .filter(|account| account.credential == "ready")
        .map(|account| {
            ensure!(
                account.observed_at.is_some(),
                "a Codex account reports no usage"
            );
            Ok(account.windows)
        })
        .collect::<Result<Vec<_>>>()?;
    Ok(crate::accounts::combined_usage(&usable))
}

fn low_codex_usage_refusal(
    windows: &[crate::accounts::types::UsageWindow],
    now: f64,
) -> Option<Value> {
    const LOW_LEFT_PERCENT: f64 = 10.0;
    let low = windows
        .iter()
        .filter(|window| window.model.is_none() && 100.0 - window.used_percent <= LOW_LEFT_PERCENT)
        .map(|window| {
            let left = format!("{}: {:.0}% left", window.label, 100.0 - window.used_percent);
            match window.resets_at {
                Some(resets_at) => format!(
                    "{left}, resets {}, in {}",
                    crate::time::rfc3339_millis(resets_at),
                    remaining(resets_at - now)
                ),
                None => left,
            }
        })
        .collect::<Vec<_>>();
    if low.is_empty() {
        return None;
    }
    Some(json!({
        "kind": "lowUsage",
        "class": "refused",
        "retryable": false,
        "message": format!(
            "OpenAI Codex subscription usage is nearly exhausted ({}). No agent was started. Tell the user and ask \
             whether to start this agent anyway or to use Claude or an explicitly selected \
             external model such as Copilot instead; native OpenAI Codex subscription models \
             share this allowance, external models do not. Wait for their \
             answer: never add --despite-low-usage or switch models on your own. If they choose \
             Codex, rerun the same command with --despite-low-usage.",
            low.join("; ")
        ),
    }))
}

fn remaining(seconds: f64) -> String {
    let minutes = (seconds.max(0.0) / 60.0).round() as i64;
    let (days, hours, minutes) = (minutes / 1440, minutes / 60 % 24, minutes % 60);
    if days > 0 {
        format!("{days} d {hours} h")
    } else if hours > 0 {
        format!("{hours} h {minutes} min")
    } else {
        format!("{minutes} min")
    }
}

fn continuation_arguments(arguments: &SpawnArgs) -> Result<()> {
    ensure!(
        arguments.model.is_none() && arguments.prompt.is_none(),
        "Use spawn_agent --resume RUN PROMPT"
    );
    ensure!(
        arguments.cwd.is_none() && arguments.title.is_none(),
        "Continuation keeps the existing conversation's directory and title"
    );
    ensure!(
        arguments.route.is_none(),
        "--route applies when a Gemini job starts; its conversation keeps that route. Start a new job to use another route."
    );
    Ok(())
}

fn select_gemini_route(settings: &mut ExecutionSettings, route: &str) -> Result<()> {
    let ExecutionSettings::Antigravity {
        route: selected, ..
    } = settings
    else {
        bail!("--route is available for Antigravity jobs");
    };
    ensure!(
        crate::providers::claude::valid_id(route),
        "Choose a valid Gemini inference route"
    );
    *selected = Some(route.to_owned());
    Ok(())
}

fn needs_catalog_for_continue(original: &ExecutionSettings, model_override: Option<&str>) -> bool {
    if original.provider() == Provider::Antigravity {
        return false;
    }
    match model_override {
        Some(model) => original.provider() == Provider::Codex || !models::is_claude_alias(model),
        None => matches!(
            original,
            ExecutionSettings::Claude { model, .. }
                if !crate::providers::claude::exec::is_native_model(model)
        ),
    }
}

fn continue_settings(
    original: &ExecutionSettings,
    model_override: Option<&str>,
    effort: Option<&str>,
    tier: Option<&str>,
    catalog: &[models::Model],
) -> Result<Option<ExecutionSettings>> {
    if model_override.is_none() && effort.is_none() && tier.is_none() {
        return Ok(None);
    }
    let (current_effort, current_tier) = match original {
        ExecutionSettings::Codex {
            effort,
            service_tier,
            ..
        } => (Some(effort.as_str()), service_tier.as_deref()),
        ExecutionSettings::Claude { effort, fast, .. } => (
            effort.as_deref(),
            Some(if *fast { "fast" } else { "standard" }),
        ),
        ExecutionSettings::Antigravity { effort, .. } => (effort.as_deref(), None),
    };
    let effective_effort = effort.or(current_effort);
    let effective_tier = tier.or(current_tier);
    let selected = match (original, model_override) {
        (_, Some(model)) => match original.provider() {
            Provider::Codex => models::codex(model, effective_effort, effective_tier, catalog)?,
            Provider::Claude => models::claude(model, effective_effort, effective_tier, catalog)?,
            Provider::Antigravity => {
                let mut selected = models::antigravity(model, effective_effort, effective_tier)?;
                if let ExecutionSettings::Antigravity {
                    route: Some(route), ..
                } = original
                {
                    select_gemini_route(&mut selected, route)?;
                }
                selected
            }
        },
        (ExecutionSettings::Claude { model, .. }, None)
            if !crate::providers::claude::exec::is_native_model(model) =>
        {
            models::claude(model, effective_effort, effective_tier, catalog)?
        }
        (_, None) => original.clone(),
    };
    Ok(Some(update_settings(original, selected, effort, tier)?))
}

fn update_settings(
    current: &ExecutionSettings,
    mut selected: ExecutionSettings,
    effort: Option<&str>,
    tier: Option<&str>,
) -> Result<ExecutionSettings> {
    match &mut selected {
        ExecutionSettings::Codex {
            effort: selected_effort,
            service_tier,
            ..
        } => {
            if let Some(effort) = effort {
                *selected_effort = effort.to_owned();
            }
            if let Some(tier) = tier {
                *service_tier = codex_service_tier(Some(tier))?;
            }
        }
        ExecutionSettings::Claude {
            effort: selected_effort,
            fast,
            ..
        } => {
            if let Some(effort) = effort {
                *selected_effort = Some(effort.to_owned());
            }
            if let Some(tier) = tier {
                ensure!(
                    matches!(tier, "standard" | "fast"),
                    "Claude supports standard or fast mode"
                );
                *fast = tier == "fast";
            }
        }
        ExecutionSettings::Antigravity {
            effort: selected_effort,
            ..
        } => {
            if let Some(effort) = effort {
                *selected_effort = Some(effort.to_owned());
            }
            ensure!(
                tier.is_none_or(|tier| tier == "standard"),
                "Gemini has no service tiers"
            );
        }
    }
    current.validate_continuation(&selected)?;
    Ok(selected)
}

fn codex_service_tier(tier: Option<&str>) -> Result<Option<String>> {
    match tier {
        None | Some("standard") => Ok(None),
        Some(tier) if SERVICE_TIERS.contains(&tier) => Ok(Some(tier.to_owned())),
        Some(tier) => bail!("Unknown Codex service tier {tier:?}"),
    }
}

async fn formatting_context(
    arguments: &CallerArgs,
    env_file: Option<&Path>,
) -> Result<(ContextView, String)> {
    if use_scoped(arguments) {
        let view = serde_json::from_value(scoped(ScopedRequest::ReadSelf {}).await?)?;
        return Ok((view, host()?.to_ascii_lowercase()));
    }
    ensure!(
        !arguments.operator,
        "Inferred formatting requires a proven agent context; provide complete explicit sender metadata for native formatting"
    );
    let endpoint = endpoint(env_file)?;
    let host: crate::wire::gateway::HostInfoResponse =
        rpc(&endpoint, "host/info", json!({})).await?;
    ensure!(
        !host.hostname.trim().is_empty(),
        "The owning gateway's hostname is unavailable"
    );
    ensure!(
        arguments.caller_context.is_some() || host.hostname == self::host()?.to_ascii_lowercase(),
        "Cannot prove this local process through another host's gateway; capture caller context on the owning host and pass --caller-context, or provide complete explicit formatting metadata"
    );
    let view = rpc(
        &endpoint,
        "agent/context/read",
        ContextReadParams {
            caller: caller(&endpoint, arguments).await?,
        },
    )
    .await?;
    Ok((view, host.hostname))
}

fn host() -> Result<String> {
    Ok(nix::unistd::gethostname()?
        .to_string_lossy()
        .split('.')
        .next()
        .context("Host has no name")?
        .to_owned())
}

async fn message(endpoint: &Endpoint, arguments: MessageArgs, text: String) -> Result<Value> {
    let delivery_id = arguments
        .delivery_id
        .unwrap_or_else(crate::ids::new_session_uuid);
    let caller = caller(endpoint, &arguments.caller).await?;
    if arguments.target.starts_with("automation:") {
        let view: ContextView =
            rpc(endpoint, "agent/context/read", ContextReadParams { caller }).await?;
        let host = host()?;
        let sender = Sender {
            agent_id: &view.sender_id,
            provider: view.context.provider.as_str(),
            host: &host,
            reply_tool: "message_agent",
            reply_target: view
                .job_id
                .as_ref()
                .map_or(view.context.thread_id.as_str(), JobId::as_str),
        };
        let text = envelope::message(&delivery_id, &sender, &text)?;
        return automations::steer(&arguments.target, &text, &delivery_id)
            .await
            .context(RequestIdentity(delivery_id));
    }
    let target = if arguments.target == "parent" {
        MessageTarget::Parent
    } else {
        MessageTarget::Selector {
            selector: arguments.target,
        }
    };
    mutation(
        endpoint,
        "agent/jobs/message",
        delivery_id.clone(),
        MessageParams {
            target,
            caller,
            delivery_id,
            text,
        },
    )
    .await
}

async fn items(endpoint: &Endpoint, target: &str, filter: &ItemFilter) -> Result<Value> {
    let view = read(endpoint, target).await?;
    let agent = view
        .agent
        .context("Job has no proven provider conversation")?;
    let ConversationBinding::Known { conversation } = agent.conversation else {
        bail!("Job's provider conversation is unknown");
    };
    let ProviderHome::Known { .. } = &conversation.provider_home else {
        bail!("Job's provider home is unknown");
    };
    let owner_paged = conversation.provider == Provider::Antigravity;
    if !owner_paged {
        let header: Value = rpc(
            endpoint,
            "thread/read",
            json!({"threadId":conversation.thread_id,"includeTurns":false}),
        )
        .await?;
        ensure!(
            header["thread"]["id"] == conversation.thread_id,
            "Gateway returned a different conversation"
        );
        ensure!(
            conversation_from_header(&header["thread"])? == conversation,
            "Conversation belongs to a different provider home"
        );
    }
    collect_items(
        endpoint,
        &conversation.thread_id,
        Some((view.job.job_id.clone(), conversation.clone())),
        filter,
    )
    .await
}

async fn collect_items(
    endpoint: &Endpoint,
    thread: &str,
    job: Option<(JobId, ConversationIdentity)>,
    filter: &ItemFilter,
) -> Result<Value> {
    let wanted = filter.wanted();
    let pages = if wanted.is_some() {
        MAX_SEARCH_PAGES
    } else {
        MAX_INVENTORY_PAGES
    };
    let mut output = Vec::new();
    let mut bytes = 0;
    let mut cursor = Value::Null;
    let mut identity = job.as_ref().map(|(_, conversation)| json!(conversation));
    'pages: for _ in 0..pages {
        let page: Value = match &job {
            Some((job_id, conversation)) if conversation.provider == Provider::Antigravity => {
                rpc(
                    endpoint,
                    "agent/jobs/items",
                    json!({"jobId":job_id,"cursor":cursor,"sortDirection":"desc"}),
                )
                .await?
            }
            Some(_) => {
                rpc(
                    endpoint,
                    "thread/items/list",
                    json!({"threadId":thread,"limit":100,"sortDirection":"desc","cursor":cursor}),
                )
                .await?
            }
            None => {
                let result: Value = rpc(
                    endpoint, "agent/conversation/items",
                    json!({"threadId":thread,"caller":Caller::Operator,"input":{"cursor":cursor,"sortDirection":"desc"}}),
                ).await?;
                ensure!(
                    result["conversation"]["threadId"] == thread,
                    "Gateway returned a different conversation"
                );
                ensure!(
                    identity
                        .as_ref()
                        .is_none_or(|value| *value == result["conversation"]),
                    "Conversation identity changed between pages"
                );
                identity = Some(result["conversation"].clone());
                result["page"].clone()
            }
        };
        for entry in page["data"]
            .as_array()
            .context("Provider returned no item page")?
        {
            if !filter.matches(&entry["item"]) {
                continue;
            }
            bytes += crate::wire::json::encoded_len(entry)?;
            ensure!(
                bytes <= 24 * 1024 * 1024 && output.len() < 20_000,
                "Provider history exceeds the client item budget; inspect native pages directly"
            );
            output.push(entry.clone());
            if wanted == Some(output.len()) {
                break 'pages;
            }
        }
        cursor = page["nextCursor"].clone();
        if cursor.is_null() {
            break;
        }
    }
    if let Some(id) = &filter.item {
        ensure!(!output.is_empty(), "This conversation has no item {id}");
    }
    ensure!(
        cursor.is_null() || wanted == Some(output.len()),
        "Provider item history exceeds {} items; inspect native pages directly",
        pages * 100
    );
    output.reverse();
    Ok(json!({"jobId":job.map(|(id, _)| id),"conversation":identity,"items":output}))
}

async fn execute(mut command: AgentCommand, env_file: Option<&Path>) -> Result<Value> {
    match command {
        AgentCommand::Wait { command } => return waits::launch(command),
        AgentCommand::Waits { cancel } => return scoped(ScopedRequest::Waits { cancel }).await,
        _ => {}
    }
    if matches!(&command, AgentCommand::NativeParent) {
        if std::env::var_os(SCOPED_SOCKET_ENV).is_some() {
            let view: ContextView =
                serde_json::from_value(scoped(ScopedRequest::ReadSelf {}).await?)?;
            ensure!(
                view.job_id.is_some(),
                "Scoped native holder route has no proven gateway job; no operator fallback is allowed"
            );
            return Ok(json!({"kind":"gatewayOwned"}));
        }
        let paths = HostPaths::from_env()?;
        let default_file = paths.state("codex-gateway.env");
        let sources = ConfigSources::load(
            env_file.or_else(|| default_file.exists().then_some(default_file.as_path())),
        )?;
        let endpoint = GatewayEndpoint::load(&sources)?;
        let claude = crate::providers::claude::settings::ClaudeSettings::load(
            &sources,
            &paths,
            endpoint.port(),
            None,
        )?;
        native_parent::run(endpoint, &claude.claude_home).await?;
        return Ok(json!({"kind":"closed"}));
    }
    if let AgentCommand::List(arguments) = &command {
        if arguments.automations {
            ensure!(
                arguments.target.is_none(),
                "Automation list filters cannot combine with a run selector"
            );
            return automations::listing(arguments).await;
        }
        if let Some(target) = &arguments.target
            && target.starts_with("automation:")
        {
            ensure!(
                !arguments.active && arguments.provider.is_none(),
                "Run inspection cannot combine list filters"
            );
            return automations::read(target).await;
        }
    }
    if let AgentCommand::Read { target, .. } = &command
        && target.starts_with("automation:")
    {
        return automations::read(target).await;
    }
    let prepared_message = if let AgentCommand::Message(arguments) = &command {
        let text = text(&arguments.text)?;
        envelope::validate_message_text(&text)?;
        Some(text)
    } else {
        None
    };
    if let AgentCommand::Receipt { delivery_id, .. } = &command
        && std::env::var_os(SCOPED_SOCKET_ENV).is_some()
    {
        return scoped(ScopedRequest::ReadMessage {
            delivery_id: delivery_id.clone(),
        })
        .await;
    }
    if let AgentCommand::Read { target, caller, .. } = &command
        && target == "self"
        && use_scoped(caller)
    {
        return scoped(ScopedRequest::ReadSelf {}).await;
    }
    if let AgentCommand::Message(arguments) = &command {
        if arguments.format_only {
            let context = if arguments.sender_id.is_none() {
                Some(formatting_context(&arguments.caller, env_file).await?)
            } else {
                None
            };
            let view = context.as_ref().map(|(view, _)| view);
            let host = match &context {
                Some((_, host)) => host.clone(),
                None => host()?,
            };
            let sender = Sender {
                agent_id: arguments
                    .sender_id
                    .as_deref()
                    .or_else(|| view.map(|view| view.sender_id.as_str()))
                    .context("Formatting has no proven sender")?,
                provider: view.map_or("native", |view| view.context.provider.as_str()),
                host: &host,
                reply_tool: arguments.reply_tool.as_deref().unwrap_or("message_agent"),
                reply_target: arguments
                    .reply_target
                    .as_deref()
                    .or_else(|| {
                        view.map(|view| {
                            view.job_id
                                .as_ref()
                                .map_or(view.conversation.thread_id.as_str(), JobId::as_str)
                        })
                    })
                    .context("Formatting has no proven reply target")?,
            };
            return Ok(Value::String(envelope::message(
                arguments
                    .delivery_id
                    .as_deref()
                    .unwrap_or(&crate::ids::new_session_uuid()),
                &sender,
                prepared_message
                    .as_deref()
                    .context("Message text was not prepared")?,
            )?));
        }
        if arguments.target == "parent" && use_scoped(&arguments.caller) {
            let delivery_id = arguments
                .delivery_id
                .clone()
                .unwrap_or_else(crate::ids::new_session_uuid);
            return scoped_mutation(
                delivery_id.clone(),
                ScopedRequest::MessageParent {
                    delivery_id,
                    text: prepared_message
                        .clone()
                        .context("Message text was not prepared")?,
                },
            )
            .await;
        }
    }
    if let AgentCommand::SetTitle {
        title,
        mutation_id,
        caller,
    } = &command
        && use_scoped(caller)
    {
        let mutation_id = mutation_id
            .clone()
            .unwrap_or_else(crate::ids::new_session_uuid);
        return scoped_mutation(
            mutation_id.clone(),
            ScopedRequest::SetTitle {
                mutation_id,
                title: title.clone(),
            },
        )
        .await;
    }
    let mut endpoint = endpoint(env_file)?;
    endpoint.host = cluster::command_host(&mut command)?;
    if let Some(thread) = cluster::resolve_command(&mut endpoint, &mut command).await?
        && !matches!(command, AgentCommand::SetParent { .. })
    {
        return cluster::native_operation(&endpoint, &thread, command, prepared_message).await;
    }
    match command {
        AgentCommand::Cluster { command } => cluster::execute(&endpoint, command).await,
        AgentCommand::SetParent {
            agent,
            parent,
            caller,
        } => cluster::set_parent(&endpoint, &agent, &parent, caller).await,
        AgentCommand::Spawn(arguments) => spawn(&endpoint, arguments).await,
        AgentCommand::Read {
            target,
            caller: arguments,
            ..
        } if target == "self" => {
            rpc(
                &endpoint,
                "agent/context/read",
                ContextReadParams {
                    caller: caller(&endpoint, &arguments).await?,
                },
            )
            .await
        }
        AgentCommand::Read { target, .. } => {
            Ok(serde_json::to_value(read(&endpoint, &target).await?)?)
        }
        AgentCommand::List(arguments) => {
            if let Some(target) = &arguments.target {
                ensure!(
                    !arguments.active && arguments.provider.is_none(),
                    "Job inspection cannot combine list filters"
                );
                return Ok(serde_json::to_value(read(&endpoint, target).await?)?);
            }
            let local = Endpoint {
                local: endpoint.local.clone(),
                host: None,
            };
            rpc(&local,"agent/cluster/list",json!({"host":endpoint.host,"local":arguments.local,"active":arguments.active,"provider":arguments.provider,"limit":arguments.last,"cursor":arguments.cursor})).await
        }
        AgentCommand::Message(arguments) => {
            message(
                &endpoint,
                arguments,
                prepared_message.context("Message text was not prepared")?,
            )
            .await
        }
        AgentCommand::Stop {
            target,
            mutation_id,
            ..
        } => {
            let mutation_id = mutation_id.unwrap_or_else(crate::ids::new_session_uuid);
            mutation(
                &endpoint,
                "agent/jobs/stop",
                mutation_id.clone(),
                StopParams {
                    job_id: resolve(&endpoint, &target).await?,
                    mutation_id,
                },
            )
            .await
        }
        AgentCommand::Dismiss {
            target,
            reason,
            mutation_id,
        } => {
            let mutation_id = mutation_id.unwrap_or_else(crate::ids::new_session_uuid);
            mutation(
                &endpoint,
                "agent/jobs/dismiss",
                mutation_id.clone(),
                DismissParams {
                    job_id: resolve(&endpoint, &target).await?,
                    mutation_id,
                    reason,
                },
            )
            .await
        }
        AgentCommand::SetTitle {
            title,
            mutation_id,
            caller: arguments,
        } => {
            let mutation_id = mutation_id.unwrap_or_else(crate::ids::new_session_uuid);
            mutation(
                &endpoint,
                "agent/context/setTitle",
                mutation_id.clone(),
                SetTitleParams {
                    caller: caller(&endpoint, &arguments).await?,
                    mutation_id,
                    title,
                },
            )
            .await
        }
        AgentCommand::Receipt { delivery_id, .. } => {
            rpc(
                &endpoint,
                "agent/messages/read",
                MessageReadParams { delivery_id },
            )
            .await
        }
        AgentCommand::Capture => Ok(serde_json::to_value(capture(&endpoint).await?)?),
        AgentCommand::Items { target, filter, .. } => items(&endpoint, &target, &filter).await,
        AgentCommand::Wait { .. }
        | AgentCommand::WaitRunner { .. }
        | AgentCommand::Waits { .. }
        | AgentCommand::NativeParent => {
            unreachable!("local command handled before operator credential loading")
        }
    }
}

fn human_listing(result: &Value) -> Result<String> {
    fn value<'a>(row: &'a Value, field: &str) -> &'a str {
        row[field].as_str().unwrap_or("unknown")
    }
    if let Some(rows) = result["agents"].as_array() {
        let mut lines = rows
            .iter()
            .map(|row| {
                format!(
                    "{}:{}  {}  {}  {}\n  {}",
                    value(row, "ownerHostId"),
                    row["run_id"]
                        .as_str()
                        .or_else(|| row["provider_session_id"].as_str())
                        .unwrap_or("unknown"),
                    value(row, "status"),
                    value(row, "provider"),
                    value(row, "model"),
                    value(row, "title")
                )
            })
            .collect::<Vec<_>>();
        if rows.is_empty() {
            lines.push("No matching agents".into());
        }
        if let Some(warnings) = result["warnings"].as_array() {
            lines.extend(warnings.iter().filter_map(Value::as_str).map(str::to_owned));
        }
        return Ok(lines.join("\n"));
    }
    let job: JobRecord = serde_json::from_value(result["job"].clone())?;
    let agent: Option<super::jobs::model::AgentRecord> =
        serde_json::from_value(result["agent"].clone())?;
    let (model, cwd) = match &job.spec {
        SpecEvidence::Known { spec } => (Some(&spec.settings), Some(&spec.cwd)),
        SpecEvidence::Expired { settings, cwd, .. } => (Some(settings), Some(cwd)),
        SpecEvidence::Unknown { .. } => (None, None),
    };
    let model = model.map_or("unknown", ExecutionSettings::model);
    let mut lines = vec![
        format!(
            "{}  {}",
            job.job_id.as_str(),
            result["status"].as_str().unwrap_or("unknown")
        ),
        format!("Model: {model}"),
        format!(
            "Directory: {}",
            cwd.map(|cwd| cwd.display().to_string())
                .unwrap_or_else(|| "unknown".into())
        ),
    ];
    if let Some(agent) = agent {
        match agent.conversation {
            ConversationBinding::Known { conversation } => lines.push(format!(
                "Conversation: {} ({})",
                conversation.thread_id,
                conversation.provider.as_str()
            )),
            ConversationBinding::Unknown { reason } => {
                lines.push(format!("Conversation: unknown ({reason})"))
            }
        }
    }
    match &job.execution {
        ExecutionState::Unknown { reason, .. } => lines.push(format!("Status evidence: {reason}")),
        ExecutionState::Terminal { terminal } => {
            if let super::jobs::model::ResultEvidence::Available { result } = &terminal.result {
                lines.push(result.text.clone());
            }
        }
        _ => {}
    }
    Ok(lines.join("\n"))
}

fn message_exit(result: &Value) -> i32 {
    match result["deliveryState"]["kind"].as_str() {
        Some("submitted" | "accepted" | "recorded") => 0,
        Some("uncertain" | "sending" | "pending") => 6,
        Some("unreachable") => 5,
        _ => 4,
    }
}

pub(crate) async fn run(command: AgentCommand, json: bool, env_file: Option<&Path>) -> Result<i32> {
    if let AgentCommand::WaitRunner { command } = command {
        waits::run(command).await?;
        return Ok(0);
    }
    let format_only = matches!(&command, AgentCommand::Message(arguments) if arguments.format_only);
    let is_message = matches!(&command, AgentCommand::Message(arguments) if !arguments.target.starts_with("automation:"));
    let human_list = matches!(&command, AgentCommand::List(arguments) if !json && !arguments.automations && !arguments.target.as_deref().is_some_and(|target| target.starts_with("automation:")));
    let compact = json
        || !matches!(
            &command,
            AgentCommand::Spawn(_)
                | AgentCommand::Message(_)
                | AgentCommand::List(_)
                | AgentCommand::Read { .. }
                | AgentCommand::Items { .. }
                | AgentCommand::Receipt { .. }
        );
    let projects_lifecycle = matches!(&command, AgentCommand::Spawn(_))
        || matches!(&command, AgentCommand::Read { target, .. } if !target.starts_with("automation:"))
        || matches!(&command, AgentCommand::List(args) if !args.automations && !args.target.as_deref().is_some_and(|target|target.starts_with("automation:")));
    let result = execute(command, env_file).await;
    let result = if projects_lifecycle {
        result.and_then(|value| {
            if value.get("job").is_some() || value.get("agents").is_some() {
                lifecycle(value)
            } else {
                Ok(value)
            }
        })
    } else {
        result
    };
    match result {
        Ok(Value::String(text)) if format_only => {
            println!("{text}");
            Ok(0)
        }
        Ok(result) if human_list => {
            println!("{}", human_listing(&result)?);
            Ok(0)
        }
        Ok(result) => {
            let exit = if is_message { message_exit(&result) } else { 0 };
            let encoded = if compact {
                serde_json::to_string(&result)?
            } else {
                serde_json::to_string_pretty(&result)?
            };
            if exit == 0 {
                println!("{encoded}");
            } else {
                eprintln!("{encoded}");
            }
            Ok(exit)
        }
        Err(error) => {
            let (exit, payload) = if let Some(error) = error.downcast_ref::<RpcFailure>() {
                let exit = cluster::error_exit(&error.0);
                (exit, error.0.clone())
            } else if let Some(error) = error.downcast_ref::<transport::TransportError>() {
                (
                    if error.submission == transport::Submission::Uncertain {
                        6
                    } else {
                        5
                    },
                    json!({"kind":if error.submission == transport::Submission::Uncertain {"submissionUncertain"} else {"unavailable"},"message":error.to_string(),"retryable":false}),
                )
            } else {
                (
                    2,
                    json!({"kind":"usage","message":format!("{error:#}"),"retryable":false}),
                )
            };
            let request_id = error
                .downcast_ref::<RequestIdentity>()
                .map(|identity| identity.0.as_str());
            let diagnostic = serde_json::to_string(
                &json!({"ok":false,"request_id":request_id,"error":payload}),
            )?;
            eprintln!("{diagnostic}");
            Ok(exit)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    async fn spawn_with_usage(
        model: &str,
        used_percent: f64,
        despite_low_usage: bool,
    ) -> (Result<Value>, Vec<Value>) {
        spawn_with_accounts(model, used_percent, &[], despite_low_usage).await
    }

    async fn spawn_with_accounts(
        model: &str,
        used_percent: f64,
        router_accounts: &[(&str, f64)],
        despite_low_usage: bool,
    ) -> (Result<Value>, Vec<Value>) {
        use futures_util::{SinkExt, StreamExt};
        use std::collections::HashMap;
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        use tokio_tungstenite::tungstenite::Message;

        let (status, accounts) = if router_accounts.is_empty() {
            (
                "503 Service Unavailable",
                json!({"error":{"code":"account_management_unavailable","message":"llm-router is not configured"}}),
            )
        } else {
            (
                "200 OK",
                json!({"codexAccounts": router_accounts.iter().map(|(credential, used)| json!({
                    "credential": credential,
                    "observedAt": 1_000_000.0,
                    "windows": [{"id":"weekly","label":"Weekly","durationMinutes":10080,"usedPercent":used,"resetsAt":1_216_000.0,"model":null}],
                })).collect::<Vec<_>>()}),
            )
        };

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let endpoint = Endpoint {
            local: GatewayEndpoint::load(&ConfigSources::from_file_vars(HashMap::from([
                ("RC_CODEX_GATEWAY_BIND_HOST".into(), "127.0.0.1".into()),
                (
                    "RC_CODEX_GATEWAY_PORT".into(),
                    listener.local_addr().unwrap().port().to_string(),
                ),
                (
                    "RC_CODEX_GATEWAY_AUTH_TOKEN".into(),
                    "isolated-agent-client-test-token-0123456789".into(),
                ),
            ])))
            .unwrap(),
            host: None,
        };
        let directory = tempfile::tempdir().unwrap();
        let arguments = SpawnArgs {
            provider_or_prompt: "codex".into(),
            model: Some(model.into()),
            prompt: Some("isolated fixture".into()),
            resume: None,
            model_override: None,
            effort: None,
            route: None,
            service_tier: None,
            fast: false,
            despite_low_usage,
            cwd: Some(directory.path().to_owned()),
            title: None,
            job_id: None,
            caller: CallerArgs {
                host: None,
                operator: true,
                caller_context: None,
            },
        };
        let mut requests = Vec::new();
        let server = async {
            loop {
                let (mut stream, _) = listener.accept().await.unwrap();
                let mut head = [0; 12];
                while stream.peek(&mut head).await.unwrap() < head.len() {
                    tokio::task::yield_now().await;
                }
                if &head == b"GET /claude/" {
                    let mut request = Vec::new();
                    while !request.ends_with(b"\r\n\r\n") {
                        request.push(stream.read_u8().await.unwrap());
                    }
                    requests.push(json!({"method":"GET /claude/accounts"}));
                    let body = accounts.to_string();
                    stream
                        .write_all(
                            format!(
                                "HTTP/1.1 {status}\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}",
                                body.len()
                            )
                            .as_bytes(),
                        )
                        .await
                        .unwrap();
                    continue;
                }
                let mut socket = tokio_tungstenite::accept_async(stream).await.unwrap();
                socket
                    .send(Message::Text(json!({"method":"daemon/ready"}).to_string()))
                    .await
                    .unwrap();
                while let Some(Ok(Message::Text(text))) = socket.next().await {
                    let request: Value = serde_json::from_str(&text).unwrap();
                    if request["method"] == "initialized" {
                        continue;
                    }
                    let response = match request["method"].as_str().unwrap() {
                        "initialize" => json!({"id":0,"result":{}}),
                        "model/list" => json!({"id":1,"result":{"data":[
                            {"id":"gpt-6.1-sol","model":"gpt-6.1-sol","supportedReasoningEfforts":[{"reasoningEffort":"medium"}],"defaultReasoningEffort":"medium"},
                            {"id":"copilot/gpt-6.1-sol","model":"copilot/gpt-6.1-sol","modelProvider":"copilot","agentProvider":"codex","supportedReasoningEfforts":[{"reasoningEffort":"medium"}],"defaultReasoningEffort":"medium"}
                        ],"nextCursor":null}}),
                        "account/rateLimits/read" => {
                            json!({"id":1,"result":{"rateLimits":{"primary":{"usedPercent":used_percent,"windowDurationMins":10080}}}})
                        }
                        "agent/jobs/start" => {
                            json!({"id":1,"error":{"kind":"fixtureAdmission","class":"refused","message":"isolated fixture refuses execution"}})
                        }
                        method => panic!("unexpected fixture request {method}"),
                    };
                    let initialized = request["method"] == "initialize";
                    if !initialized {
                        requests.push(request);
                    }
                    socket
                        .send(Message::Text(response.to_string()))
                        .await
                        .unwrap();
                    if !initialized {
                        break;
                    }
                }
            }
        };
        let result = tokio::select! {
            result = spawn(&endpoint, arguments) => result,
            () = server => panic!("fixture server stopped"),
        };
        (result, requests)
    }

    #[tokio::test]
    async fn external_codex_models_skip_subscription_usage_before_admission() {
        let model = "copilot/gpt-6.1-sol";
        let (result, requests) = spawn_with_usage(model, 100.0, false).await;
        assert_eq!(
            result.unwrap_err().downcast_ref::<RpcFailure>().unwrap().0["kind"],
            "fixtureAdmission"
        );
        assert!(
            !requests
                .iter()
                .any(|request| request["method"] == "account/rateLimits/read")
        );
        let admitted = requests
            .iter()
            .find(|request| request["method"] == "agent/jobs/start")
            .unwrap();
        assert_eq!(
            admitted["params"]["spec"]["settings"]["modelProvider"],
            "copilot"
        );
        assert_eq!(admitted["params"]["spec"]["settings"]["model"], model);
    }

    #[tokio::test]
    async fn native_codex_models_refuse_low_usage_unless_explicitly_overridden() {
        let (result, requests) = spawn_with_usage("gpt-6.1-sol", 100.0, false).await;
        let error = result.unwrap_err();
        let refusal = &error.downcast_ref::<RpcFailure>().unwrap().0;
        assert_eq!(refusal["kind"], "lowUsage");
        assert_eq!(cluster::error_exit(refusal), 4);
        assert!(
            !requests
                .iter()
                .any(|request| request["method"] == "agent/jobs/start")
        );
        for (used_percent, override_usage) in [(89.0, false), (100.0, true)] {
            let (result, requests) =
                spawn_with_usage("gpt-6.1-sol", used_percent, override_usage).await;
            assert_eq!(
                result.unwrap_err().downcast_ref::<RpcFailure>().unwrap().0["kind"],
                "fixtureAdmission"
            );
            assert_eq!(
                requests
                    .iter()
                    .any(|request| request["method"] == "account/rateLimits/read"),
                !override_usage
            );
        }
    }

    #[tokio::test]
    async fn low_codex_usage_counts_every_usable_router_account_together() {
        let exhausted = ("ready", 100.0);
        let (result, requests) = spawn_with_accounts(
            "gpt-6.1-sol",
            100.0,
            &[exhausted, ("ready", 21.0), ("expired", 100.0)],
            false,
        )
        .await;
        assert_eq!(
            result.unwrap_err().downcast_ref::<RpcFailure>().unwrap().0["kind"],
            "fixtureAdmission"
        );
        assert!(
            !requests
                .iter()
                .any(|request| request["method"] == "account/rateLimits/read")
        );

        let (result, requests) =
            spawn_with_accounts("gpt-6.1-sol", 0.0, &[exhausted, ("ready", 84.0)], false).await;
        let error = result.unwrap_err();
        let refusal = &error.downcast_ref::<RpcFailure>().unwrap().0;
        assert_eq!(refusal["kind"], "lowUsage");
        assert!(
            refusal["message"]
                .as_str()
                .unwrap()
                .contains("Weekly across 2 accounts: 8% left")
        );
        assert!(
            !requests
                .iter()
                .any(|request| request["method"] == "agent/jobs/start")
        );
    }

    #[test]
    fn low_codex_usage_refuses_with_exit_four_and_names_the_override() {
        let now = 1_000_000.0;
        let window = |used_percent: f64, model: Option<&str>| crate::accounts::types::UsageWindow {
            id: "codex:primary".into(),
            label: "Weekly".into(),
            duration_minutes: Some(10080),
            used_percent,
            resets_at: Some(now + 2.5 * 86_400.0),
            model: model.map(str::to_owned),
            observed_at: None,
        };
        assert!(
            low_codex_usage_refusal(&[window(89.0, None), window(99.0, Some("other"))], now)
                .is_none()
        );
        assert_eq!(
            low_codex_usage_refusal(&[window(90.0, None)], now).unwrap()["kind"],
            "lowUsage"
        );
        let refusal = low_codex_usage_refusal(&[window(96.0, None)], now).unwrap();
        assert_eq!(cluster::error_exit(&refusal), 4);
        let message = refusal["message"].as_str().unwrap();
        assert!(message.contains("Weekly: 4% left, resets 1970-01-15T01:46:40.000Z, in 2 d 12 h"));
        assert!(message.contains("--despite-low-usage"));
    }

    #[test]
    fn ultrafast_is_an_explicit_launch_and_resume_tier() {
        use clap::{Parser, error::ErrorKind};

        for invocation in [
            vec!["codex", "codex-sol", "prompt"],
            vec!["--resume", "previous", "prompt"],
        ] {
            let mut args = vec!["gateway", "agent", "spawn"];
            args.extend(invocation);
            args.extend(["--service-tier", "ultrafast"]);
            let parsed = crate::config::Args::try_parse_from(&args).unwrap();
            let Some(crate::config::Command::Agent { command, .. }) = parsed.command else {
                panic!("expected an agent spawn");
            };
            let AgentCommand::Spawn(spawn) = *command else {
                panic!("expected an agent spawn");
            };
            assert_eq!(spawn.service_tier.as_deref(), Some("ultrafast"));
            args.push("--fast");
            assert_eq!(
                crate::config::Args::try_parse_from(&args)
                    .err()
                    .unwrap()
                    .kind(),
                ErrorKind::ArgumentConflict
            );
        }
    }

    #[test]
    fn a_continuation_refuses_a_new_gemini_route() {
        use clap::Parser;

        let spawn = |extra: &[&str]| {
            let mut args = vec![
                "gateway", "agent", "spawn", "--resume", "previous", "prompt",
            ];
            args.extend(extra);
            let parsed = crate::config::Args::try_parse_from(&args).unwrap();
            let Some(crate::config::Command::Agent { command, .. }) = parsed.command else {
                panic!("expected an agent spawn");
            };
            let AgentCommand::Spawn(spawn) = *command else {
                panic!("expected an agent spawn");
            };
            spawn
        };
        assert!(continuation_arguments(&spawn(&[])).is_ok());
        assert_eq!(
            continuation_arguments(&spawn(&["--route", "vertex"]))
                .unwrap_err()
                .to_string(),
            "--route applies when a Gemini job starts; its conversation keeps that route. Start a new job to use another route."
        );
    }

    #[test]
    fn every_agent_command_accepts_json() {
        use clap::Parser;
        for command in [
            vec!["spawn", "codex", "fixture", "prompt"],
            vec!["list"],
            vec!["read", "self"],
            vec!["message", "parent", "text"],
            vec!["stop", "target"],
            vec!["dismiss", "target", "reason"],
            vec!["set-title", "title"],
            vec!["set-parent", "child", "current"],
            vec!["capture"],
            vec!["receipt", "receipt-id"],
            vec!["items", "target"],
            vec!["cluster", "list"],
            vec!["native-parent"],
        ] {
            for before in [true, false] {
                let mut args = vec!["gateway", "agent"];
                if before {
                    args.push("--json");
                }
                args.extend(command.clone());
                if !before {
                    args.push("--json");
                }
                let parsed = crate::config::Args::try_parse_from(&args).unwrap();
                assert!(
                    matches!(
                        parsed.command,
                        Some(crate::config::Command::Agent { json: true, .. })
                    ),
                    "{args:?}"
                );
            }
        }
    }

    #[test]
    fn lifecycle_preserves_result_delivery_attention_and_legacy_fields() {
        use super::super::jobs::model::*;
        let mut job = super::super::jobs::store_tests::job(1);
        job.attention = Some(Attention::Surfaced {
            reason: "delivery needs attention".into(),
        });
        job.execution = ExecutionState::Terminal {
            terminal: Terminal {
                at_ms: Some(123),
                execution: None,
                git: GitSnapshot::Unknown {
                    reason: "fixture".into(),
                },
                outcome: JobOutcome::Completed,
                result: ResultEvidence::Available {
                    result: JobResult {
                        text: String::new(),
                        truncated: false,
                    },
                },
                completion: Completion::Required {
                    payload: CompletionPayload::Expired {
                        delivery_id: "callback-id".into(),
                        fingerprint: "fingerprint".into(),
                    },
                    delivery: DeliveryState::Recorded {
                        receipt: "exact-receipt".into(),
                    },
                },
                cleanup: CleanupState::Complete,
            },
        };
        let input = json!({"ownerHostId":"owner","parent":null,"job":job,"agent":null});
        let projected = lifecycle(input.clone()).unwrap();
        assert_eq!(projected["job"], input["job"]);
        assert_eq!(projected["status"], "completed");
        assert_eq!(
            projected["result"],
            json!({"kind":"available","result":{"text":"","truncated":false}})
        );
        assert_eq!(projected["resultText"], "");
        assert_eq!(
            projected["delivery"],
            input["job"]["execution"]["terminal"]["completion"]["delivery"]
        );
        assert_eq!(projected["attention"], input["job"]["attention"]);
        assert_eq!(projected["run_id"], input["job"]["jobId"]);
        assert_eq!(projected["agentId"], projected["agent_id"]);
        assert_eq!(projected["detailsLoaded"], true);
        assert!(projected.get("agents").is_none());
        let mut unavailable = input;
        unavailable["job"]["execution"]["terminal"]["result"] =
            json!({"kind":"unavailable","reason":"no transcript"});
        let unavailable = lifecycle(unavailable).unwrap();
        assert_eq!(unavailable["result"]["reason"], "no transcript");
        assert!(unavailable["resultText"].is_null());
        let listed = lifecycle(json!({"agents":[{"run_id":"job","agent_id":"agent","status":"working","ownerHostId":"owner"}]})).unwrap();
        let row = &listed["agents"][0];
        assert_eq!(row["status"], "working");
        assert_eq!(row["result"], json!({"kind":"notLoaded"}));
        assert!(row["resultText"].is_null());
        assert!(row["delivery"].is_null());
        assert_eq!(row["detailsLoaded"], false);
    }

    #[test]
    fn message_delivery_failures_return_nonzero_without_changing_receipt() {
        for (kind, exit) in [
            ("unreachable", 5),
            ("uncertain", 6),
            ("blocked", 4),
            ("failed", 4),
            ("sending", 6),
            ("pending", 6),
        ] {
            assert_eq!(
                message_exit(
                    &json!({"deliveryId":"same-id","deliveryState":{"kind":kind,"reason":"not accepted"}})
                ),
                exit
            );
        }
        for kind in ["submitted", "accepted", "recorded"] {
            assert_eq!(
                message_exit(&json!({"deliveryId":"same-id","deliveryState":{"kind":kind}})),
                0
            );
        }
        assert_eq!(message_exit(&json!({"deliveryId":"same-id"})), 4);
    }

    #[test]
    fn human_list_preserves_unknown_status_and_missing_model() {
        let output = human_listing(&json!({"agents":[{"run_id":"agent-claude-old","status":"unknown","provider":"claude","model":null,"title":null}],"warnings":[]})).unwrap();
        assert!(output.contains("agent-claude-old  unknown  claude  unknown"));
        assert!(!output.contains("null"));
        assert_eq!(
            human_listing(&json!({"agents":[],"warnings":[]})).unwrap(),
            "No matching agents"
        );
    }

    #[test]
    fn item_filters_read_text_not_encoding() {
        let item = json!({"id":"i1","result":{"content":[{"text":"First \"Line\"\nnext"}]}});
        let search = |text: &str| ItemFilter {
            search: Some(text.into()),
            ..ItemFilter::default()
        };
        assert!(search("first \"line\"\nNEXT").matches(&item));
        assert!(!search("missing").matches(&item));
        assert_eq!(search("x").wanted(), Some(20));
        let exact = ItemFilter {
            item: Some("i1".into()),
            ..ItemFilter::default()
        };
        assert!(exact.matches(&item) && exact.wanted() == Some(1));
        assert!(ItemFilter::default().matches(&item) && ItemFilter::default().wanted().is_none());
    }

    #[test]
    fn continuation_validates_effort_and_preserves_external_or_historical_claude_models() {
        let catalog = models::tests::catalog();
        let external = ExecutionSettings::Claude {
            model: "copilot/gemini-4-argon".into(),
            effort: Some("high".into()),
            fast: false,
        };
        let historical_native = ExecutionSettings::Claude {
            model: "claude-opus-4-7".into(),
            effort: Some("medium".into()),
            fast: false,
        };
        assert_eq!(
            continue_settings(&external, None, None, None, &[]).unwrap(),
            None
        );
        assert!(needs_catalog_for_continue(&external, None));
        assert!(!needs_catalog_for_continue(&historical_native, None));
        assert!(!needs_catalog_for_continue(
            &historical_native,
            Some("sonnet")
        ));
        assert!(needs_catalog_for_continue(
            &historical_native,
            Some("copilot/gemini-4-argon")
        ));
        assert_eq!(
            continue_settings(&external, None, Some("medium"), Some("standard"), &catalog).unwrap(),
            Some(ExecutionSettings::Claude {
                model: "copilot/gemini-4-argon".into(),
                effort: Some("medium".into()),
                fast: false,
            })
        );
        assert!(continue_settings(&external, None, Some("xhigh"), None, &catalog).is_err());
        assert!(continue_settings(&external, None, None, Some("fast"), &catalog).is_err());
        assert!(continue_settings(&external, Some("opus"), None, None, &catalog).is_err());
        assert!(
            continue_settings(&external, Some("copilot/other-model"), None, None, &catalog)
                .is_err()
        );
        assert_eq!(
            continue_settings(&historical_native, None, Some("high"), Some("fast"), &[]).unwrap(),
            Some(ExecutionSettings::Claude {
                model: "claude-opus-4-7".into(),
                effort: Some("high".into()),
                fast: true,
            })
        );
        assert_eq!(
            continue_settings(&historical_native, Some("sonnet"), None, None, &[]).unwrap(),
            Some(ExecutionSettings::Claude {
                model: "sonnet".into(),
                effort: Some("medium".into()),
                fast: false,
            })
        );
        assert!(
            continue_settings(
                &historical_native,
                Some("copilot/gemini-4-argon"),
                Some("high"),
                None,
                &catalog
            )
            .is_err()
        );
    }
}
