use anyhow::{Context, Result, bail, ensure};
use serde::Deserialize;
use serde_json::{Value, json};

use super::Gateway;
use crate::agents::jobs::context::ProvenCaller;
use crate::agents::jobs::model::{ConversationIdentity, Origin, Provider, ProviderHome};
use crate::platform::process::{ProcessInstance, ancestry};
use crate::rpc::error::RpcCode;
use crate::rpc::{RpcError, RpcResult};
use crate::wire::agent_jobs::*;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct NativeToolContext {
    thread_id: String,
    turn_id: String,
    tool_call_id: String,
    #[serde(deserialize_with = "ProcessInstance::deserialize_native")]
    root_process_identity: ProcessInstance,
}

impl Gateway {
    pub(crate) fn job_coordination_socket(&self) -> Result<std::path::PathBuf> {
        self.jobs.coordination_socket()
    }

    pub(crate) fn job_host_name(&self) -> Result<String> {
        let host = nix::unistd::gethostname()?;
        Ok(host
            .to_str()
            .context("host name is not UTF-8")?
            .split('.')
            .next()
            .context("host name is empty")?
            .to_owned())
    }

    pub(crate) fn job_claude(
        &self,
    ) -> Result<std::sync::Arc<crate::providers::claude::ClaudeSupervisor>> {
        self.claude_agent()
            .context("Claude provider is unavailable")
    }

    pub(crate) fn job_new_claude_conversation(&self) -> Result<ConversationIdentity> {
        self.agent_conversation(&crate::providers::claude::claude_thread_id(
            &crate::ids::new_session_uuid(),
        ))
    }

    pub(crate) async fn job_validate_claude_selection(
        &self,
        selection: &crate::providers::claude::ClaudeSelection,
        new: bool,
    ) -> Result<()> {
        crate::providers::claude::exec::resolve(&self.claude_settings, selection, None, new)
            .await?;
        Ok(())
    }

    pub(crate) fn job_antigravity(
        &self,
    ) -> Result<std::sync::Arc<crate::providers::antigravity::Antigravity>, RpcError> {
        if let Some(provider) = self.antigravity() {
            return Ok(std::sync::Arc::clone(provider));
        }
        Err(match self.antigravity_setup_failure.get() {
            Some(error) => RpcError::new(
                RpcCode::Unavailable,
                format!("Antigravity is unavailable on this host: {error}"),
            ),
            None => RpcError::new(
                RpcCode::InvalidRequest,
                "this gateway has no Antigravity provider; start the job with --host on the member whose gateway runs Google's agy",
            )
            .with_data(crate::rpc::error::RpcData::Raw(
                json!({"class":"unsupported","retryable":false}),
            )),
        })
    }

    pub(crate) async fn job_validate_antigravity(
        &self,
        prompt: &str,
        model: &str,
        effort: Option<&str>,
        route: Option<&str>,
    ) -> Result<(), RpcError> {
        self.job_antigravity()?
            .validate_job(prompt, model, effort, route)
            .await
            .map_err(|error| match error.code {
                RpcCode::Unavailable => error,
                _ => error.with_data(crate::rpc::error::RpcData::Raw(json!({"class":"usage"}))),
            })
    }

    pub(crate) async fn job_provider_ready(&self, provider: Provider) -> bool {
        match provider {
            Provider::Codex => self.codex_ready().await,
            Provider::Claude => self.claude_agent().is_some(),
            Provider::Antigravity => self.antigravity().is_some(),
        }
    }

    pub(crate) async fn job_provider_recovery_complete(&self, provider: Provider) -> Result<bool> {
        match provider {
            Provider::Codex => Ok(!self.codex_recovery_pending().await),
            Provider::Claude => self.claude_recovery_complete().await,
            Provider::Antigravity => Ok(true),
        }
    }

    pub(crate) async fn agent_jobs_rpc(&self, method: &str, params: Value) -> RpcResult {
        fn decode<T: serde::de::DeserializeOwned>(params: Value) -> Result<T, RpcError> {
            serde_json::from_value(params)
                .map_err(|error| RpcError::new(RpcCode::InvalidParams, error.to_string()))
        }
        match method {
            "agent/context/capture" => Ok(json!(self.capture_job_context(decode(params)?).await?)),
            "agent/context/read" => {
                let request: ContextReadParams = decode(params)?;
                Ok(json!(self.job_context_view(request.caller).await?))
            }
            "agent/context/setTitle" => {
                let request: SetTitleParams = decode(params)?;
                let view = self.job_context_view(request.caller).await?;
                self.jobs
                    .gateway()?
                    .rename_thread(
                        &json!({"threadId":view.conversation.thread_id,"name":request.title}),
                    )
                    .await
            }
            "agent/jobs/start" => {
                if self.is_draining() {
                    return Err(RpcError::draining());
                }
                let mut request: StartParams = decode(params)?;
                let authority = self.cluster_authority(&request.caller).await?;
                Self::inherit_job_scope(&authority, &mut request.spec)?;
                let origin = self.resolve_job_caller(&request.caller).await?;
                Ok(json!(self.jobs.start(request, origin).await?))
            }
            "agent/jobs/continue" => {
                if self.is_draining() {
                    return Err(RpcError::draining());
                }
                let request: ContinueParams = decode(params)?;
                self.authorize_existing(&request.agent_id, &request.caller)
                    .await?;
                let origin = self.resolve_job_caller(&request.caller).await?;
                Ok(json!(self.jobs.continue_job(request, origin).await?))
            }
            "agent/jobs/read" => {
                let request: ReadParams = decode(params)?;
                Ok(json!(self.jobs.read(&request.job_id).await?))
            }
            "agent/jobs/items" => {
                let request: ItemsParams = decode(params)?;
                let view = self.jobs.read(&request.job_id).await?;
                let Some(crate::agents::jobs::model::ConversationBinding::Known { conversation }) =
                    view.agent.map(|agent| agent.conversation)
                else {
                    return Err(RpcError::new(
                        RpcCode::InvalidRequest,
                        "Job has no proven provider conversation",
                    ));
                };
                if self.agent_conversation(&conversation.thread_id)? != conversation {
                    return Err(RpcError::new(
                        RpcCode::InvalidRequest,
                        "Job's conversation belongs to another provider home",
                    ));
                }
                Ok(self
                    .cluster_history_page(
                        "thread/items/list",
                        json!({"threadId":conversation.thread_id,"limit":100,"sortDirection":"asc","cursor":request.cursor}),
                    )
                    .await?)
            }
            "agent/jobs/list" => {
                let request: ListParams = decode(params)?;
                match &request.selector {
                    ListSelector::Caller { caller } => match self.resolve_job_caller(caller).await?
                    {
                        Origin::Parent { conversation } => Ok(json!(
                            self.jobs
                                .children(&conversation, request.limit, request.cursor)
                                .await?
                        )),
                        _ => Err(RpcError::new(
                            RpcCode::InvalidParams,
                            "caller-scoped listing requires an agent identity",
                        )),
                    },
                    _ => Ok(json!(self.jobs.list(request).await?)),
                }
            }
            "agent/jobs/stop" => Ok(json!(self.jobs.stop(decode(params)?).await?)),
            "agent/jobs/dismiss" => Ok(json!(self.jobs.dismiss(decode(params)?).await?)),
            "agent/messages/read" => {
                let request: MessageReadParams = decode(params)?;
                Ok(json!(
                    self.jobs
                        .store()
                        .await?
                        .message(request.delivery_id)
                        .await?
                ))
            }
            "agent/jobs/message" => self.job_message(decode(params)?).await,
            _ => Err(RpcError::new(
                RpcCode::MethodNotFound,
                "Unknown delegated-agent method",
            )),
        }
    }

    pub(crate) async fn job_native_call(&self, method: &str, params: Value) -> Result<Value> {
        self.call_control(method, params).await
    }

    pub(crate) async fn job_validate_codex_ultrafast(
        &self,
        model: &str,
        cwd: &std::path::Path,
    ) -> Result<()> {
        let mut draining = self.draining.subscribe();
        let config = async {
            let response = self
                .job_native_call("config/read", json!({"cwd":cwd,"includeLayers":false}))
                .await
                .context("Could not read the Codex feature policy for Ultrafast")?;
            let config = response["config"]
                .as_object()
                .context("Codex returned no effective configuration")?;
            ensure!(
                config
                    .get("features")
                    .and_then(|features| features["ultrafast_mode"].as_bool())
                    != Some(false),
                "Ultrafast is disabled by Codex feature policy (ultrafast_mode)"
            );
            Ok(())
        };
        tokio::select! {
            biased;
            _ = draining.wait_for(|value| *value) => Err(RpcError::draining().into()),
            result = async { tokio::try_join!(config, self.require_advertised_ultrafast(model)) } => {
                result.map(|_| ())
            }
        }
    }

    async fn require_advertised_ultrafast(&self, model: &str) -> Result<()> {
        let mut cursor = Value::Null;
        for _ in 0..50 {
            let page = self
                .job_native_call(
                    "model/list",
                    json!({"cursor":cursor,"limit":100,"includeHidden":true}),
                )
                .await
                .context("Could not read the Codex model catalog for Ultrafast")?;
            let models = page["data"]
                .as_array()
                .context("Codex returned no model catalog data")?;
            if let Some(row) = models
                .iter()
                .find(|row| row["model"].as_str() == Some(model))
            {
                ensure!(
                    row["serviceTiers"].as_array().is_some_and(|tiers| {
                        tiers.iter().any(|tier| tier["id"] == "ultrafast")
                    }),
                    "Codex model {model} does not advertise the Ultrafast service tier"
                );
                return Ok(());
            }
            cursor = page["nextCursor"].clone();
            if cursor.is_null() {
                bail!("Codex model {model} is absent from the native model catalog");
            }
        }
        bail!("Codex model catalog exceeded its page limit")
    }

    pub(crate) fn job_codex_home(&self) -> Result<std::path::PathBuf> {
        Ok(self.codex.provider_home()?.to_owned())
    }

    pub(crate) async fn job_inspect_turn(&self, thread: &str, turn: &str) -> crate::rpc::RpcResult {
        self.inspect_execution(json!({"threadId":thread,"turnId":turn}))
            .await
    }

    pub(crate) async fn job_process_context(
        &self,
        process: ProcessInstance,
    ) -> Result<ProvenCaller> {
        ancestry(process)
            .next()
            .transpose()?
            .context("caller process is not a live application process")?;
        tokio::time::timeout(std::time::Duration::from_secs(3), async {
            loop {
                if let Some(caller) = self.find_job_process_context(process).await? {
                    return Ok(caller);
                }
                tokio::time::sleep(std::time::Duration::from_millis(25)).await;
            }
        }).await.context("caller is outside a live agent tool process or its owner is unavailable; capture context before detaching and pass --caller-context explicitly, or select deliberate --operator work")?
    }

    async fn find_job_process_context(
        &self,
        process: ProcessInstance,
    ) -> Result<Option<ProvenCaller>> {
        if let Some(provider) = self.antigravity() {
            for ancestor in ancestry(process).map_while(Result::ok) {
                if let Some((thread_id, turn_id)) = provider.owned_process_session(ancestor) {
                    return Ok(Some(ProvenCaller {
                        conversation: self.agent_conversation(&thread_id)?,
                        process: ancestor,
                        turn_id: Some(turn_id),
                        tool_call_id: None,
                    }));
                }
            }
        }
        let native = tokio::time::timeout(
            std::time::Duration::from_secs(3),
            self.call_control("daemon/toolContext", process.native_value()),
        )
        .await
        .unwrap_or_else(|_| Err(anyhow::anyhow!("native caller identity lookup timed out")));
        let (native, native_failure) = match native {
            Ok(value) => (
                serde_json::from_value::<Option<NativeToolContext>>(
                    value
                        .get("context")
                        .cloned()
                        .context("native caller context reply has no context field")?,
                )?,
                None,
            ),
            Err(error) => (None, Some(error)),
        };
        let claude_home = self.claude_settings.claude_home.clone();
        let mut found_process = false;
        for candidate in ancestry(process) {
            let candidate = candidate.map_err(|error| {
                let message = format!("No Codex tool root or Claude session owner was proved below the failing process: {error:#}");
                error.context(message)
            })?;
            found_process = true;
            if native
                .as_ref()
                .is_some_and(|context| candidate == context.root_process_identity)
            {
                let context = native.as_ref().context("native caller owner disappeared")?;
                ensure!(
                    !context.thread_id.is_empty()
                        && !context.turn_id.is_empty()
                        && !context.tool_call_id.is_empty(),
                    "native tool context is incomplete"
                );
                return Ok(Some(ProvenCaller {
                    conversation: ConversationIdentity {
                        provider: Provider::Codex,
                        provider_home: ProviderHome::Known {
                            path: self.job_codex_home()?,
                        },
                        thread_id: context.thread_id.clone(),
                    },
                    process: candidate,
                    turn_id: Some(context.turn_id.clone()),
                    tool_call_id: Some(context.tool_call_id.clone()),
                }));
            }
            if let Some(supervisor) = self.claude_agent()
                && let Some((thread_id, turn_id)) =
                    supervisor.owned_process_session(candidate).await
            {
                return Ok(Some(ProvenCaller {
                    conversation: ConversationIdentity {
                        provider: Provider::Claude,
                        provider_home: ProviderHome::Known { path: claude_home },
                        thread_id,
                    },
                    process: candidate,
                    turn_id,
                    tool_call_id: None,
                }));
            }
            if let Some(owner) =
                crate::providers::claude::native_parent::prove_owner(&claude_home, candidate)
                    .await?
            {
                return Ok(Some(ProvenCaller {
                    conversation: ConversationIdentity {
                        provider: Provider::Claude,
                        provider_home: ProviderHome::Known { path: claude_home },
                        thread_id: crate::providers::claude::claude_thread_id(&owner.session_uuid),
                    },
                    process: candidate,
                    turn_id: None,
                    tool_call_id: None,
                }));
            }
        }
        ensure!(found_process, "caller has no verifiable process ancestry");
        ensure!(
            native.is_none(),
            "native tool owner is outside the verified caller ancestry"
        );
        if let Some(error) = native_failure {
            return Err(error).context("caller could not be proved; native process mapping was unavailable and no Claude owner matched");
        }
        Ok(None)
    }

    async fn capture_job_context(&self, request: CaptureParams) -> Result<CapturedContext> {
        let pid = i32::try_from(request.pid)?;
        let process = ProcessInstance {
            pid,
            birth: request.birth,
        };
        ensure!(
            crate::platform::process::identify_instance(pid)? == Some(process),
            "caller process identity is stale or incompatible"
        );
        let proven = self.job_process_context(process).await?;
        Ok(self.jobs.contexts.capture(proven).await)
    }

    pub(super) async fn resolve_job_caller(&self, caller: &Caller) -> Result<Origin> {
        match caller {
            Caller::Operator => Ok(Origin::TopLevel),
            Caller::Forwarded {
                host, authority, ..
            } => Ok(match authority {
                crate::wire::cluster::CallerAuthority::Operator => Origin::TopLevel,
                crate::wire::cluster::CallerAuthority::Agent { conversation, .. } => {
                    Origin::RemoteParent {
                        host: host.clone(),
                        conversation: conversation.clone(),
                    }
                }
            }),
            Caller::Captured { context_id } => {
                let saved = self.jobs.contexts.get(context_id).await?;
                if saved.conversation.provider == Provider::Antigravity {
                    ensure!(
                        crate::platform::process::identify_instance(saved.process.pid)?
                            == Some(saved.process)
                            && self
                                .antigravity()
                                .and_then(|provider| provider.owned_process_session(saved.process))
                                .is_some_and(|(thread, turn)| thread
                                    == saved.conversation.thread_id
                                    && Some(turn) == saved.turn_id),
                        "captured Antigravity runtime no longer owns this turn"
                    );
                }
                if saved.conversation.provider == Provider::Claude {
                    let managed = match self.claude_agent() {
                        Some(provider) => provider
                            .owned_process_session(saved.process)
                            .await
                            .map(|(thread, _)| thread),
                        None => None,
                    };
                    let current = match managed {
                        Some(thread) => {
                            ensure!(
                                crate::platform::process::identify_instance(saved.process.pid)?
                                    .is_some_and(|process| process == saved.process),
                                "captured Claude runtime owner is no longer live"
                            );
                            Some(thread)
                        }
                        None => crate::providers::claude::native_parent::prove_owner(
                            &self.claude_settings.claude_home,
                            saved.process,
                        )
                        .await?
                        .map(|owner| {
                            crate::providers::claude::claude_thread_id(&owner.session_uuid)
                        }),
                    };
                    ensure!(
                        current.as_deref() == Some(saved.conversation.thread_id.as_str()),
                        "captured caller owner changed; recapture from the originating agent"
                    );
                }
                Ok(Origin::Parent {
                    conversation: saved.conversation,
                })
            }
        }
    }

    pub(super) async fn job_context_view(&self, caller: Caller) -> Result<ContextView> {
        if let Caller::Forwarded { authority, .. } = &caller {
            let crate::wire::cluster::CallerAuthority::Agent { conversation, .. } = authority
            else {
                anyhow::bail!("operator has no sender conversation");
            };
            return Ok(ContextView {
                context: CapturedContext {
                    context_id: String::new(),
                    provider: conversation.provider,
                    thread_id: conversation.thread_id.clone(),
                    turn_id: None,
                },
                conversation: conversation.clone(),
                sender_id: conversation.thread_id.clone(),
                job_id: None,
            });
        }
        let Caller::Captured { context_id } = &caller else {
            anyhow::bail!("operator intent has no agent sender identity")
        };
        self.resolve_job_caller(&caller).await?;
        let saved = self.jobs.contexts.get(context_id).await?;
        let agent = self
            .jobs
            .agent_for_conversation(&saved.conversation)
            .await?;
        let job_id = agent.as_ref().and_then(|agent| agent.latest_job_id.clone());
        let sender_id = job_id
            .as_ref()
            .map(|id| id.as_str().to_owned())
            .unwrap_or_else(|| saved.conversation.thread_id.clone());
        Ok(ContextView {
            context: CapturedContext {
                context_id: context_id.clone(),
                provider: saved.conversation.provider,
                thread_id: saved.conversation.thread_id.clone(),
                turn_id: saved.turn_id,
            },
            conversation: saved.conversation,
            sender_id,
            job_id,
        })
    }

    pub(crate) async fn scoped_job_rpc(
        &self,
        peer: ProcessInstance,
        request: ScopedRequest,
    ) -> RpcResult {
        if let ScopedRequest::GitChange {
            directory,
            checkout,
        } = request
        {
            tokio::time::timeout(std::time::Duration::from_millis(240), async {
                let owner = self.job_process_context(peer).await?;
                self.observe_git(owner, directory, checkout).await
            })
            .await
            .context("git capture deadline")??;
            return Ok(Value::Null);
        }
        let proven = self.job_process_context(peer).await?;
        let request = match request {
            ScopedRequest::Legacy { socket, request } => {
                self.jobs
                    .store()
                    .await?
                    .verify_legacy_socket(proven.conversation.clone(), socket)
                    .await?;
                if matches!(*request, ScopedRequest::Legacy { .. }) {
                    return Err(RpcError::new(
                        RpcCode::InvalidParams,
                        "nested scoped migration is not permitted",
                    ));
                }
                *request
            }
            request => request,
        };
        let context = self.jobs.contexts.capture(proven).await;
        let caller = Caller::Captured {
            context_id: context.context_id.clone(),
        };
        let view = self.job_context_view(caller.clone()).await?;
        if matches!(
            request,
            ScopedRequest::RegisterWait { .. } | ScopedRequest::Waits { .. }
        ) {
            return self
                .wait_rpc(peer, view.conversation, request)
                .await
                .map_err(RpcError::from);
        }
        if view.job_id.is_none() && !matches!(&request, ScopedRequest::Capture {}) {
            return Err(RpcError::new(
                RpcCode::InvalidRequest,
                "scoped route has no registered calling job",
            ));
        }
        match request {
            ScopedRequest::Legacy { .. } | ScopedRequest::GitChange { .. } => Err(RpcError::new(
                RpcCode::InvalidParams,
                "nested scoped migration is not permitted",
            )),
            ScopedRequest::RegisterWait { .. } | ScopedRequest::Waits { .. } => unreachable!(),
            ScopedRequest::Capture {} => Ok(json!(context)),
            ScopedRequest::ReadSelf {} => Ok(json!(view)),
            ScopedRequest::ReadMessage { delivery_id } => {
                let record = self.jobs.store().await?.message(delivery_id).await?;
                if record.sender
                    != (Origin::Parent {
                        conversation: view.conversation,
                    })
                {
                    return Err(RpcError::new(
                        RpcCode::InvalidRequest,
                        "scoped message inspection requires the exact sender conversation",
                    ));
                }
                Ok(json!(record))
            }
            ScopedRequest::MessageParent { delivery_id, text } => {
                self.job_message(MessageParams {
                    target: MessageTarget::Parent,
                    caller,
                    delivery_id,
                    text,
                })
                .await
            }
            ScopedRequest::SetTitle { mutation_id, title } => {
                self.agent_jobs_rpc(
                    "agent/context/setTitle",
                    json!(SetTitleParams {
                        caller,
                        mutation_id,
                        title
                    }),
                )
                .await
            }
        }
    }
}

#[cfg(all(test, target_os = "macos"))]
mod tests;

#[cfg(all(test, target_os = "linux"))]
#[path = "agent_jobs/linux_tests.rs"]
mod linux_tests;

#[cfg(test)]
mod antigravity_tests;
