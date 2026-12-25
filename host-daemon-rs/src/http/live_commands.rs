use std::convert::Infallible;
use std::sync::Arc;

use axum::Json;
use axum::body::{Body, Bytes};
use axum::extract::State;
use axum::extract::rejection::JsonRejection;
use axum::http::{StatusCode, header};
use axum::response::{IntoResponse, Response};
use futures_util::{StreamExt, stream};
use serde_json::json;

use super::server::HttpState;
use super::server::auth::Authorized;
use crate::config::HostPaths;
use crate::gateway::Gateway;
use crate::gateway::live_commands::{CommandEvent, CommandRequest, OutputStream, Unavailable};

pub(super) async fn start(
    State(state): State<HttpState>,
    Authorized(grant): Authorized,
    body: Result<Json<CommandRequest>, JsonRejection>,
) -> Response {
    let mut request = match body {
        Ok(Json(request)) => request,
        Err(error) => return refused(StatusCode::BAD_REQUEST, error.to_string()),
    };
    let denied = || refused(StatusCode::FORBIDDEN, "This version cannot run commands.");
    let Some(visual) = request.visual.take() else {
        return denied();
    };
    match tokio::task::spawn_blocking(move || visual.allowed(&HostPaths::from_env()?)).await {
        Ok(Ok(true)) => {}
        Ok(Ok(false)) => return denied(),
        _ => {
            return refused(
                StatusCode::INTERNAL_SERVER_ERROR,
                "Cannot read this version.",
            );
        }
    }
    let credentials = state.installation_credentials;
    let revoked = async move { credentials.revoked(&grant).await };
    respond(&state.gateway, request, revoked).await
}

fn refused(status: StatusCode, message: impl Into<String>) -> Response {
    (status, Json(json!({"error": message.into()}))).into_response()
}

pub(crate) async fn respond(
    gateway: &Arc<Gateway>,
    request: CommandRequest,
    revoked: impl Future<Output = ()> + Send + 'static,
) -> Response {
    if let Err(error) = request.validate() {
        return refused(StatusCode::BAD_REQUEST, error.to_string());
    }
    let run = match gateway.run_live_command(request).await {
        Ok(run) => run,
        Err(Unavailable::Restarting) => {
            return refused(StatusCode::SERVICE_UNAVAILABLE, "The host is restarting.");
        }
        Err(Unavailable::Busy) => {
            return refused(
                StatusCode::SERVICE_UNAVAILABLE,
                "This host already runs its maximum of live commands.",
            );
        }
        Err(Unavailable::Codex(message)) => return refused(StatusCode::BAD_GATEWAY, message),
    };
    let frames = stream::unfold(Some(run), |run| async move {
        let mut run = run?;
        let event = run.next().await;
        let over = matches!(event, CommandEvent::Exit(_) | CommandEvent::Failed(_));
        Some((frame(event), (!over).then_some(run)))
    });
    (
        [
            (header::CONTENT_TYPE, "application/octet-stream"),
            (header::CACHE_CONTROL, "no-store"),
        ],
        Body::from_stream(frames.map(Ok::<_, Infallible>).take_until(revoked)),
    )
        .into_response()
}

fn frame(event: CommandEvent) -> Bytes {
    let (kind, payload) = match event {
        CommandEvent::Alive => (0, Vec::new()),
        CommandEvent::Output(OutputStream::Stdout, bytes) => (1, bytes),
        CommandEvent::Output(OutputStream::Stderr, bytes) => (2, bytes),
        CommandEvent::Exit(code) => (3, code.to_be_bytes().to_vec()),
        CommandEvent::Failed(message) => (4, message.into_bytes()),
    };
    let length = u32::try_from(payload.len()).expect("a Codex frame is at most 32 MiB");
    let mut frame = Vec::with_capacity(5 + payload.len());
    frame.push(kind);
    frame.extend(length.to_be_bytes());
    frame.extend(payload);
    frame.into()
}
