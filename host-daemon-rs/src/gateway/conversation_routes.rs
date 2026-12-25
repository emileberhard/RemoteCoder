use std::sync::Arc;

use anyhow::Result;
use serde_json::{Value, json};

use super::{ConversationProviderChange, Gateway};
use crate::providers::antigravity::is_antigravity_thread_id;
use crate::providers::claude::{session_uuid_from_thread_id, valid_id};
use crate::providers::router::{Router, RouterError};
use crate::rpc::error::{RpcCode, RpcData, RpcError};

pub(crate) struct RouteError {
    pub(crate) status: u16,
    pub(crate) code: &'static str,
    pub(crate) message: &'static str,
}

impl RouteError {
    pub(super) const fn new(status: u16, code: &'static str, message: &'static str) -> Self {
        Self {
            status,
            code,
            message,
        }
    }

    pub(crate) fn from_router(failure: anyhow::Error) -> Self {
        match failure.downcast_ref::<RouterError>() {
            Some(RouterError::Refused { status: 403, .. }) => Self::new(
                403,
                "route_not_available",
                "This provider is unavailable for this conversation",
            ),
            Some(RouterError::Refused { status: 404, .. }) => Self::new(
                404,
                "route_not_supported",
                "The inference router does not support conversation overrides",
            ),
            Some(RouterError::Refused { status: 409, .. }) => Self::new(
                409,
                "route_capacity_exhausted",
                "The inference router has reached its override limit. Clear an existing override to add another.",
            ),
            _ => Self::new(
                503,
                "router_unavailable",
                "Conversation provider settings are unavailable",
            ),
        }
    }

    pub(crate) fn installation() -> Self {
        Self::new(
            503,
            "installation_unavailable",
            "This gateway could not verify the Codex installation",
        )
    }
}

impl From<RouteError> for RpcError {
    fn from(error: RouteError) -> Self {
        let code = match error.status {
            400 => RpcCode::InvalidParams,
            409 => RpcCode::Conflict,
            _ => RpcCode::Unavailable,
        };
        RpcError::new(code, error.message).with_data(RpcData::Raw(
            json!({"kind": error.code, "retryable": false}),
        ))
    }
}

impl Gateway {
    pub(crate) fn set_inference_router(&self, router: Arc<Router>) {
        assert!(
            self.inference_router.set(router).is_ok(),
            "inference router already set"
        );
    }

    pub(crate) async fn inference_reachable(&self) -> bool {
        match self.inference_router.get() {
            Some(router) if router.configured() => router.reachable().await,
            _ => true,
        }
    }

    pub(crate) async fn thread_routes_path(&self) -> Result<String> {
        let Some(home) = self.codex_home() else {
            return Ok("accounts/thread-routes".into());
        };
        let value = tokio::fs::read_to_string(home.join("installation_id")).await?;
        let id = crate::ids::parse_uuid(value.trim())
            .ok_or_else(|| anyhow::anyhow!("Codex installation identity is invalid"))?;
        Ok(format!(
            "accounts/thread-routes?installation={}",
            crate::ids::format_uuid(id)
        ))
    }
}

pub(crate) async fn set(
    gateway: &Gateway,
    thread_id: &str,
    route: Option<String>,
) -> Result<Value, RouteError> {
    if route.as_deref().is_some_and(|id| !valid_id(id)) {
        return Err(invalid_route());
    }
    if is_antigravity_thread_id(thread_id) {
        let provider = gateway.antigravity().ok_or_else(|| {
            RouteError::new(
                503,
                "provider_unavailable",
                "Antigravity is unavailable on this gateway",
            )
        })?;
        provider
            .set_route(thread_id, route)
            .await
            .map_err(|error| match error.code {
                RpcCode::Conflict => busy(),
                RpcCode::InvalidParams => invalid_route(),
                _ => RouteError::new(
                    503,
                    "conversation_unavailable",
                    "This gateway could not verify or update the Antigravity conversation",
                ),
            })?;
        return Ok(json!({}));
    }
    let claude_id = session_uuid_from_thread_id(thread_id);
    let id = claude_id.unwrap_or(thread_id);
    if !crate::ids::parse_uuid(id).is_some_and(|parsed| crate::ids::format_uuid(parsed) == id) {
        return Err(invalid_route());
    }
    let agent = gateway.claude_agent();
    let _lifecycle = if claude_id.is_some() {
        let agent = agent.as_ref().ok_or_else(|| {
            RouteError::new(
                503,
                "provider_unavailable",
                "Claude is unavailable on this gateway",
            )
        })?;
        Some(agent.lock_lifecycle(thread_id).await)
    } else {
        None
    };
    match gateway.conversation_provider_change(thread_id).await {
        Ok(ConversationProviderChange::Allowed) => {}
        Ok(ConversationProviderChange::ExternalProvider) if route.is_none() => {}
        Ok(ConversationProviderChange::ExternalProvider) => {
            return Err(RouteError::new(
                403,
                "route_not_supported",
                "This conversation uses a provider configured on its host",
            ));
        }
        Ok(ConversationProviderChange::Busy) => return Err(busy()),
        Err(_) => {
            return Err(RouteError::new(
                503,
                "conversation_unavailable",
                "This gateway could not verify the conversation",
            ));
        }
    }
    write_route(gateway, thread_id, route).await
}

pub(super) async fn write_route(
    gateway: &Gateway,
    thread_id: &str,
    route: Option<String>,
) -> Result<Value, RouteError> {
    let path = gateway
        .thread_routes_path()
        .await
        .map_err(|_| RouteError::installation())?;
    let router = gateway
        .inference_router
        .get()
        .ok_or_else(|| RouteError::from_router(RouterError::NotConfigured.into()))?;
    router
        .put(&path, json!({"thread_id": thread_id, "route": route}))
        .await
        .map_err(RouteError::from_router)
}

fn invalid_route() -> RouteError {
    RouteError::new(
        400,
        "invalid_request",
        "Choose a valid conversation and provider",
    )
}

fn busy() -> RouteError {
    RouteError::new(
        409,
        "conversation_busy",
        "Change the provider after the current turn finishes",
    )
}

#[cfg(test)]
mod tests {
    use std::collections::HashMap;
    use std::os::unix::fs::PermissionsExt;

    use axum::{Json, Router as HttpRouter, extract::Query, routing::put};

    use super::*;
    use crate::providers::codex::daemon::CodexAppServer;
    use crate::providers::router::RouterConfig;
    use crate::test_support::{FakeControl, TestGateway};

    #[tokio::test]
    async fn codex_route_rpc_uses_its_verified_installation_and_refuses_a_running_turn() {
        let home = tempfile::tempdir().unwrap();
        let directory = home.path().canonicalize().unwrap();
        let installation = "117b9bbd-26ba-47fd-a853-86c09d2279f6";
        let thread = "47b4fb2e-552d-4c54-b62d-85bf015af0e4";
        let key = directory.join("key");
        std::fs::write(directory.join("installation_id"), installation).unwrap();
        std::fs::write(&key, "fixture-router-key").unwrap();
        std::fs::set_permissions(&key, std::fs::Permissions::from_mode(0o600)).unwrap();

        let app = HttpRouter::new().route("/accounts/thread-routes", put(
            move |Query(query): Query<HashMap<String, String>>, Json(body): Json<Value>| async move {
                assert_eq!(query.get("installation").map(String::as_str), Some(installation));
                assert_eq!(body, json!({"thread_id":thread,"route":null}));
                Json(json!({"routes": {}, "claude": [], "codex": ["subscription"]}))
            },
        ));
        let (address, server) = crate::test_support::serve(app).await;
        let gateway = TestGateway::with_codex(
            Arc::new(CodexAppServer::new_for_test_socket(directory)),
            None,
        );
        gateway.set_inference_router(Arc::new(
            Router::new(Some(RouterConfig::local_for_test(address, key))).unwrap(),
        ));

        let mut control = FakeControl::attach(&gateway, 4).await.requests;
        for activity in ["idle", "active"] {
            let native = async {
                let raw = tokio::time::timeout(std::time::Duration::from_secs(3), control.recv())
                    .await
                    .unwrap()
                    .unwrap();
                let request: Value = serde_json::from_str(&raw).unwrap();
                assert_eq!(request["method"], "thread/read");
                assert_eq!(request["params"]["threadId"], thread);
                gateway
                    .control_requests
                    .lock()
                    .unwrap()
                    .remove(request["id"].as_str().unwrap())
                    .unwrap()
                    .send(Ok(
                        json!({"thread":{"modelProvider":"openai","status":{"type":activity}}}),
                    ))
                    .unwrap();
            };
            let (response, ()) = tokio::join!(
                gateway.update_conversation_settings(json!({"threadId":thread,"route":null})),
                native,
            );
            if activity == "idle" {
                assert_eq!(response.unwrap(), json!({"status":"applied","route":null}));
            } else {
                assert_eq!(
                    response.unwrap_err().response(&Value::Null)["error"]["data"]["kind"],
                    "conversation_busy"
                );
            }
        }
        server.abort();
    }
}
