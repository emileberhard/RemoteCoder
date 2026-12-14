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
            for model in models.iter_mut() {
                set_dictation_input(model, supports_dictation, Some("codex"));
            }
            if final_page {
                if let Some(external) = self.external_providers.as_deref() {
                    models.extend(external.model_rows().into_iter().map(|mut model| {
                        set_dictation_input(&mut model, supports_dictation, None);
                        model
                    }));
                }
                models.extend(claude.into_iter().map(|mut model| {
                    set_dictation_input(&mut model, false, None);
                    model
                }));
            }
        }
        Ok(listing)
    }
}

fn set_dictation_input(model: &mut Value, matched_runtime: bool, default_harness: Option<&str>) {
    if !model.is_object() {
        return;
    }
    let harness = model
        .get("agentProvider")
        .map_or(default_harness, Value::as_str);
    let direct = matched_runtime
        && harness == Some("codex")
        && model["inputModalities"]
            .as_array()
            .is_some_and(|values| values.iter().any(|value| value == "audio"));
    model["dictationInput"] = json!(if direct { "direct" } else { "text" });
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::notifications::history::NotificationOrigin;
    use crate::test_support::{FakeControl, TestGateway};

    #[test]
    fn dictation_external_rows_require_an_explicit_codex_harness() {
        for (harness, expected) in [
            (None, "text"),
            (Some("claude"), "text"),
            (Some("codex"), "direct"),
        ] {
            let mut row = json!({"inputModalities":["audio"]});
            if let Some(harness) = harness {
                row["agentProvider"] = json!(harness);
            }
            set_dictation_input(&mut row, true, None);
            assert_eq!(row["dictationInput"], expected);
        }
    }

    #[tokio::test]
    async fn dictation_direct_model_hint_requires_the_codex_harness_audio_and_matched_runtime() {
        let gateway = TestGateway::new();
        let mut control = FakeControl::attach(&gateway, 8).await;
        let models = json!([
            {"id":"untagged","inputModalities":["audio"]},
            {"id":"codex","agentProvider":"codex","inputModalities":["audio"]},
            {"id":"claude","agentProvider":"claude","inputModalities":["audio"]},
            {"id":"text","agentProvider":"codex","inputModalities":["text"]},
            {"id":"unknown","agentProvider":"other","inputModalities":["audio"]}
        ]);
        for matched in [true, false] {
            *gateway.control_init_result.lock().await = Some(json!({"dictationAudioV1":matched}));
            let result = tokio::spawn({
                let gateway = gateway.clone();
                async move { gateway.model_list(json!({})).await.unwrap() }
            });
            let raw = control.requests.recv().await.unwrap();
            let request: Value = serde_json::from_str(&raw).unwrap();
            assert_eq!(request["method"], "model/list");
            gateway
                .handle_control_text(
                    json!({"id":request["id"], "result":{"data":models,"nextCursor":null}})
                        .to_string(),
                    NotificationOrigin::Control { opened_after: 0 },
                )
                .await;
            let response = result.await.unwrap();
            let hints: Vec<_> = response["data"]
                .as_array()
                .unwrap()
                .iter()
                .map(|row| row["dictationInput"].as_str().unwrap())
                .collect();
            let native = if matched { "direct" } else { "text" };
            assert_eq!(hints, [native, native, "text", "text", "text"]);
        }
    }
}
