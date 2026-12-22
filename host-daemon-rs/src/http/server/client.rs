use anyhow::Result;
use axum::Json;
use axum::body::Bytes;
use axum::extract::ws::WebSocketUpgrade;
use axum::extract::{FromRequestParts, State};
use axum::http::request::Parts;
use axum::http::{HeaderMap, StatusCode};
use axum::response::{IntoResponse, Response};
use serde_json::json;
use tracing::warn;

use crate::navigation::EncryptedNavigationEventRequest;
use crate::observability::app_logs::{AppLogError, warn_rejected};
use crate::providers::codex::daemon::MAX_WEBSOCKET_BYTES;

use super::HttpState;
use super::auth::{Authorized, bearer_token, header_value};

pub(super) const DEVICE_HEADER: &str = "x-remotecoder-device";

pub(super) const SEGMENT_HEADER: &str = "x-remotecoder-segment";

pub(super) async fn version(_: Authorized) -> Json<&'static crate::build_identity::BuildIdentity> {
    Json(&crate::build_identity::IDENTITY)
}

pub(super) async fn health(State(state): State<HttpState>, _: Authorized) -> Response {
    let identity = match state.gateway.host_identity().await {
        Ok(identity) => identity,
        Err(_) => {
            return (
                StatusCode::INTERNAL_SERVER_ERROR,
                Json(json!({"status":"error","message":"host identity unavailable"})),
            )
                .into_response();
        }
    };
    match state.gateway.daemon_ready().await {
        Ok(ready) => {
            let (active_turn_count, active_turn_inventory_available) =
                state.gateway.reported_active_turn_status().await;
            (
                StatusCode::OK,
                Json(json!({
                "status": "ok",
                "hostId": identity.host_id,
                "incarnation": identity.incarnation,
                "codexPid": ready.codex_pid,
                "codexVersion": state.codex_version,
                "codexCodeModeHostPath": state.codex_code_mode_host_path,
                "startedAt": ready.started_at_unix_seconds,
                "draining": state.gateway.is_draining(),
                "activeTurnCount": active_turn_count,
                "activeTurnInventoryAvailable": active_turn_inventory_available,
                // Reported only. Claude health never changes "status" or removes
                // "codexPid": install-launchagent.zsh gates installs on that contract.
                "claude": state.gateway.claude_health().await,
                "lanEndpoint": state.lan_endpoint,
                "fullDiskAccess": state.full_disk_access,
                "features": {
                    "automations": crate::config::host_profile::AutomationAuthority::capability(),
                    "speech": {"available":state.router.configured(), "reason":if state.router.configured() { None } else { Some("routerNotConfigured") }},
                    "conversationReview": {"available":state.router.configured(), "reason":if state.router.configured() { None } else { Some("routerNotConfigured") }},
                    "routerAccounts": {"available":state.router.configured(), "reason":if state.router.configured() { None } else { Some("routerNotConfigured") }},
                },
                })),
            )
                .into_response()
        }
        Err(_) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({"status":"error","message":"codex unavailable","hostId":identity.host_id,"incarnation":identity.incarnation})),
        )
            .into_response(),
    }
}

pub(super) async fn diagnostics(State(state): State<HttpState>, _: Authorized) -> Response {
    match state.gateway.daemon_ready().await {
        Ok(ready) => match state.gateway.daemon_diagnostics().await {
            Ok(codex_diagnostics) => (
                StatusCode::OK,
                Json(json!({
                    "codexPid": ready.codex_pid,
                    "codexDiagnostics": codex_diagnostics,
                })),
            )
                .into_response(),
            Err(error) => {
                warn!(%error, "failed to read app-server resource diagnostics");
                (
                    StatusCode::INTERNAL_SERVER_ERROR,
                    Json(json!({"status":"error","message":"codex diagnostics unavailable"})),
                )
                    .into_response()
            }
        },
        Err(error) => {
            warn!(%error, "app-server is unavailable for resource diagnostics");
            (
                StatusCode::INTERNAL_SERVER_ERROR,
                Json(json!({"status":"error","message":"codex unavailable"})),
            )
                .into_response()
        }
    }
}

pub(super) async fn ws(
    ws: WebSocketUpgrade,
    State(state): State<HttpState>,
    Authorized(grant): Authorized,
) -> Response {
    let gateway = state.gateway.clone();
    ws.max_message_size(MAX_WEBSOCKET_BYTES)
        .max_frame_size(MAX_WEBSOCKET_BYTES)
        .on_upgrade(move |socket| async move {
            let cancelled = tokio_util::sync::CancellationToken::new();
            let connection = gateway.handle_ws(socket, cancelled.clone(), grant.clone());
            tokio::pin!(connection);
            tokio::select! {
                _ = &mut connection => return,
                () = state.installation_credentials.revoked(&grant) => {}
            }
            cancelled.cancel();
            connection.await;
        })
        .into_response()
}

/// Receives one gzipped JSONL log segment from an app client and stores it
/// verbatim. Bearer-authed exactly like `/health` and `/ws`.
pub(super) async fn app_logs(
    State(state): State<HttpState>,
    _: Authorized,
    headers: HeaderMap,
    body: Bytes,
) -> Response {
    let device = header_value(&headers, DEVICE_HEADER);
    let segment = header_value(&headers, SEGMENT_HEADER);
    // The store does synchronous filesystem work (directory sweep + a write
    // of up to 16 MB); keep it off the async workers shared with /ws.
    let stored = {
        let app_logs = state.app_logs.clone();
        let device = device.to_string();
        let segment = segment.to_string();
        tokio::task::spawn_blocking(move || app_logs.store(&device, &segment, &body)).await
    };
    let Ok(result) = stored else {
        return (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({ "error": "storage task failed" })),
        )
            .into_response();
    };
    match result {
        Ok(stored) => {
            if let Some(outcome) = &stored.cap {
                state.journal.app_logs(outcome.event(), outcome.fields());
            }
            (
                StatusCode::OK,
                Json(json!({ "stored": stored.path.file_name().and_then(|name| name.to_str()) })),
            )
                .into_response()
        }
        Err(error) => {
            warn_rejected(device, &error);
            let status = match error {
                AppLogError::Io(_) => StatusCode::INTERNAL_SERVER_ERROR,
                AppLogError::InvalidSegment | AppLogError::NotGzip => {
                    StatusCode::UNPROCESSABLE_ENTITY
                }
                AppLogError::InvalidDevice => StatusCode::BAD_REQUEST,
            };
            (status, Json(json!({ "error": error.message() }))).into_response()
        }
    }
}

pub(super) async fn navigation_events(
    State(state): State<HttpState>,
    NavigationToken(token): NavigationToken,
    Json(request): Json<EncryptedNavigationEventRequest>,
) -> Response {
    match state.gateway.navigation().ingest(&token, request).await {
        Ok(response) => (StatusCode::OK, Json(json!(response))).into_response(),
        Err(error) => {
            let message = error.to_string();
            let status = if error.is::<crate::navigation::InvalidNavigationUploadToken>() {
                StatusCode::UNAUTHORIZED
            } else {
                StatusCode::BAD_REQUEST
            };
            warn!(%error, "navigation event rejected");
            (status, Json(json!({ "error": message }))).into_response()
        }
    }
}

/// Only the token's presence is checked here; the navigation owner decides
/// whether it is valid once it has the request it belongs to.
pub(super) struct NavigationToken(String);

#[axum::async_trait]
impl FromRequestParts<HttpState> for NavigationToken {
    type Rejection = Response;

    async fn from_request_parts(parts: &mut Parts, _: &HttpState) -> Result<Self, Self::Rejection> {
        bearer_token(&parts.headers)
            .map(|token| Self(token.to_owned()))
            .ok_or_else(|| {
                (
                    StatusCode::UNAUTHORIZED,
                    Json(json!({ "error": "missing navigation upload token" })),
                )
                    .into_response()
            })
    }
}
