use super::Gateway;
use super::agent_gateway::native_error;
use crate::providers::external::ExternalProviders;
use crate::rpc::error::RpcCode;
use crate::rpc::{RpcError, RpcResult};
use anyhow::anyhow;
use serde_json::{Value, json};

pub(super) fn admission_failure(error: &RpcError) -> anyhow::Error {
    anyhow!(error.response(&Value::Null)["error"].to_string())
}

impl Gateway {
    pub(super) async fn admit_native(
        &self,
        method: &str,
        params: &mut Value,
    ) -> std::result::Result<bool, RpcError> {
        let inherit_model = method == "thread/fork"
            && params["experimentalPredictionMode"] != true
            && params["path"].as_str().is_none_or(str::is_empty)
            && params["model"].is_null()
            && params["config"]["model"].is_null();
        if self.external_providers.is_none() && !inherit_model {
            return Ok(false);
        }
        let source = match ExternalProviders::thread_to_inspect(method, params) {
            Some(thread) => Some(self.thread_model_selection(&thread).await?),
            None => None,
        };
        let model = source.as_ref().and_then(|(_, model)| model.as_deref());
        let inherited = inherit_model && model.is_some();
        if inherited {
            params["model"] = json!(model);
        }
        let Some(external) = self.external_providers.as_deref() else {
            return Ok(inherited);
        };
        let rewritten = external
            .admit(
                method,
                params,
                source.as_ref().map(|(provider, _)| provider.as_str()),
                model,
            )
            .await?;
        Ok(inherited || rewritten)
    }

    pub(super) async fn start_on_fallback(
        &self,
        params: &mut Value,
    ) -> std::result::Result<(), RpcError> {
        match self.external_providers.as_deref() {
            Some(external) => external.start_on_fallback(params).await,
            _ => Ok(()),
        }
    }

    async fn thread_model_selection(
        &self,
        thread: &str,
    ) -> std::result::Result<(String, Option<String>), RpcError> {
        let response = self
            .call_control_unadmitted(
                "thread/read",
                json!({"threadId": thread, "includeTurns": false}),
            )
            .await
            .map_err(|error| native_error(&error))?;
        let provider = response
            .pointer("/thread/modelProvider")
            .and_then(Value::as_str)
            .filter(|provider| !provider.is_empty())
            .map(str::to_owned)
            .ok_or_else(|| {
                RpcError::new(
                    RpcCode::Unavailable,
                    "Codex reported no model provider for this conversation",
                )
            })?;
        let model = response
            .pointer("/thread/model")
            .and_then(Value::as_str)
            .map(str::to_owned);
        Ok((provider, model))
    }

    pub(super) async fn model_list(&self, params: Value) -> RpcResult {
        let refresh_external = async {
            if let Some(external) = self.external_providers.as_deref() {
                external.refresh().await;
            }
        };
        let claude_rows = async {
            match self.claude_agent() {
                Some(agent) => agent.model_rows().await,
                None => Vec::new(),
            }
        };
        let (listing, (), claude) = tokio::join!(
            self.call_control("model/list", params),
            refresh_external,
            claude_rows
        );
        let mut listing = listing.map_err(|error| native_error(&error))?;
        let supports_dictation = self.codex_supports_dictation().await;
        let final_page = listing["nextCursor"].is_null();
        if let Some(models) = listing["data"].as_array_mut() {
            if final_page {
                if let Some(external) = self.external_providers.as_deref() {
                    models.extend(external.model_rows());
                }
                models.extend(claude);
            }
            for model in models.iter_mut().filter(|model| model.is_object()) {
                let direct = supports_dictation
                    && model["inputModalities"]
                        .as_array()
                        .is_some_and(|values| values.iter().any(|value| value == "audio"));
                model["dictationInput"] = json!(if direct { "direct" } else { "text" });
            }
        }
        Ok(listing)
    }
}
