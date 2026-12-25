use std::convert::Infallible;
use std::sync::Arc;

use axum::Json;
use axum::body::{Body, Bytes};
use axum::extract::State;
use axum::http::{StatusCode, header};
use axum::response::{IntoResponse, Response};
use futures_util::{StreamExt, stream};
use serde_json::json;

use super::server::HttpState;
use super::server::auth::Authorized;
use crate::gateway::Gateway;
use crate::gateway::live_commands::{CommandEvent, CommandRequest, OutputStream, Unavailable};

pub(super) async fn start(
    State(state): State<HttpState>,
    Authorized(grant): Authorized,
    body: Bytes,
) -> Response {
    let credentials = state.installation_credentials;
    let revoked = async move { credentials.revoked(&grant).await };
    respond(&state.gateway, &body, revoked).await
}

pub(crate) async fn respond(
    gateway: &Arc<Gateway>,
    body: &[u8],
    revoked: impl Future<Output = ()> + Send + 'static,
) -> Response {
    let refused =
        |status, message: String| (status, Json(json!({"error": message}))).into_response();
    let request = match serde_json::from_slice::<CommandRequest>(body)
        .map_err(anyhow::Error::from)
        .and_then(|request| request.validate().map(|()| request))
    {
        Ok(request) => request,
        Err(error) => return refused(StatusCode::BAD_REQUEST, error.to_string()),
    };
    let run = match gateway.run_live_command(request).await {
        Ok(run) => run,
        Err(Unavailable::Restarting) => {
            return refused(
                StatusCode::SERVICE_UNAVAILABLE,
                "The host is restarting.".into(),
            );
        }
        Err(Unavailable::Busy) => {
            return refused(
                StatusCode::SERVICE_UNAVAILABLE,
                "This host already runs its maximum of live commands.".into(),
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
