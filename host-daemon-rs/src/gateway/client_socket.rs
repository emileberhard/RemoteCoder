use std::borrow::Cow;
use std::future::Future;
use std::pin::Pin;
use std::task::{Context, Poll, ready};

use axum::body::Body;
use axum::extract::ws::{CloseFrame, Message};
use axum::extract::{FromRequest, Request};
use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use futures_util::{Sink, SinkExt, Stream};
pub(crate) use yawc::WebSocketError;
use yawc::close::CloseCode;
use yawc::{CompressionLevel, Frame, HttpStream, OpCode, Options, UpgradeFut, WebSocket};

use crate::providers::codex::daemon::MAX_WEBSOCKET_BYTES;

const COMPRESSION_LEVEL: u32 = 5;
const EXCLUSIVE_MESSAGE_LIMIT: usize = MAX_WEBSOCKET_BYTES + 1;

pub(crate) struct ClientSocketUpgrade {
    response: Response,
    upgrade: UpgradeFut,
}

impl ClientSocketUpgrade {
    pub(crate) fn on_upgrade<F>(
        self,
        serve: impl FnOnce(ClientSocket) -> F + Send + 'static,
    ) -> Response
    where
        F: Future<Output = ()> + Send + 'static,
    {
        let upgrade = self.upgrade;
        tokio::spawn(async move {
            match upgrade.await {
                Ok(socket) => serve(ClientSocket(socket)).await,
                Err(error) => tracing::warn!(%error, "client WebSocket upgrade failed"),
            }
        });
        self.response
    }
}

#[axum::async_trait]
impl<S: Send + Sync> FromRequest<S> for ClientSocketUpgrade {
    type Rejection = Response;

    async fn from_request(mut request: Request, _: &S) -> Result<Self, Response> {
        let options = Options::default()
            .with_limits(EXCLUSIVE_MESSAGE_LIMIT, EXCLUSIVE_MESSAGE_LIMIT)
            .with_compression_level(CompressionLevel::new(COMPRESSION_LEVEL));
        WebSocket::upgrade_with_options(&mut request, options)
            .map(|(response, upgrade)| Self {
                response: response.map(|_| Body::empty()),
                upgrade,
            })
            .map_err(|error| (StatusCode::BAD_REQUEST, error.to_string()).into_response())
    }
}

pub(crate) struct ClientSocket(WebSocket<HttpStream>);

impl Stream for ClientSocket {
    type Item = Result<Message, WebSocketError>;

    fn poll_next(self: Pin<&mut Self>, context: &mut Context<'_>) -> Poll<Option<Self::Item>> {
        Poll::Ready(match ready!(self.get_mut().0.poll_next_frame(context)) {
            Ok(frame) => Some(message(frame)),
            Err(WebSocketError::ConnectionClosed) => None,
            Err(error) => Some(Err(error)),
        })
    }
}

impl Sink<Message> for ClientSocket {
    type Error = WebSocketError;

    fn poll_ready(
        self: Pin<&mut Self>,
        context: &mut Context<'_>,
    ) -> Poll<Result<(), WebSocketError>> {
        self.get_mut().0.poll_ready_unpin(context)
    }

    fn start_send(self: Pin<&mut Self>, message: Message) -> Result<(), WebSocketError> {
        self.get_mut().0.start_send_unpin(frame(message))
    }

    fn poll_flush(
        self: Pin<&mut Self>,
        context: &mut Context<'_>,
    ) -> Poll<Result<(), WebSocketError>> {
        self.get_mut().0.poll_flush_unpin(context)
    }

    fn poll_close(
        self: Pin<&mut Self>,
        context: &mut Context<'_>,
    ) -> Poll<Result<(), WebSocketError>> {
        self.get_mut().0.poll_close_unpin(context)
    }
}

fn message(frame: Frame) -> Result<Message, WebSocketError> {
    Ok(match frame.opcode() {
        OpCode::Text => Message::Text(
            String::from_utf8(frame.into_payload().into())
                .map_err(|_| WebSocketError::InvalidUTF8)?,
        ),
        OpCode::Binary | OpCode::Continuation => Message::Binary(frame.into_payload().into()),
        OpCode::Ping => Message::Ping(frame.into_payload().into()),
        OpCode::Pong => Message::Pong(frame.into_payload().into()),
        OpCode::Close => Message::Close(match frame.close_code() {
            Some(code) => Some(CloseFrame {
                code: code.into(),
                reason: Cow::Owned(frame.close_reason()?.unwrap_or_default().to_owned()),
            }),
            None => None,
        }),
    })
}

fn frame(message: Message) -> Frame {
    match message {
        Message::Text(text) => Frame::text(text),
        Message::Binary(bytes) => Frame::binary(bytes),
        Message::Ping(payload) => Frame::ping(payload),
        Message::Pong(payload) => Frame::pong(payload),
        Message::Close(Some(close)) => {
            Frame::close(CloseCode::from(close.code), close.reason.as_bytes())
        }
        Message::Close(None) => Frame::close(CloseCode::Normal, []),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::{Router, routing::get};
    use futures_util::StreamExt;

    #[tokio::test]
    async fn a_client_that_offers_compression_gets_exact_messages_pongs_and_close_codes() {
        let app = Router::new().route(
            "/ws",
            get(|upgrade: ClientSocketUpgrade| async move {
                assert!(
                    upgrade
                        .response
                        .headers()
                        .contains_key("sec-websocket-extensions")
                );
                upgrade.on_upgrade(|mut socket| async move {
                    while let Some(Ok(message)) = socket.next().await {
                        match message {
                            Message::Text(text) if text == "stop" => break,
                            Message::Text(text) => socket.send(Message::Text(text)).await.unwrap(),
                            _ => {}
                        }
                    }
                    let _ = socket
                        .send(Message::Close(Some(crate::gateway::restarting_close())))
                        .await;
                })
            }),
        );
        let (address, _server) = crate::test_support::serve(app).await;
        let url = format!("ws://{address}/ws").parse().unwrap();
        let mut client = WebSocket::connect(url)
            .with_options(
                Options::default()
                    .with_limits(EXCLUSIVE_MESSAGE_LIMIT, EXCLUSIVE_MESSAGE_LIMIT)
                    .with_balanced_compression(),
            )
            .await
            .unwrap();
        for text in ["kort 🎄".to_owned(), "åäö \"rad\"\n".repeat(300_000)] {
            client.send(Frame::text(text.clone())).await.unwrap();
            let echoed = client.next_frame().await.unwrap();
            assert_eq!(echoed.as_str(), text);
        }
        client.send(Frame::ping("still there")).await.unwrap();
        let pong = client.next_frame().await.unwrap();
        assert_eq!(
            (pong.opcode(), pong.payload().as_ref()),
            (OpCode::Pong, &b"still there"[..])
        );
        client.send(Frame::text("stop")).await.unwrap();
        let close = client.next_frame().await.unwrap();
        assert_eq!(close.close_code().map(u16::from), Some(4012));
        assert_eq!(close.close_reason().unwrap(), Some("gateway restarting"));
    }
}
