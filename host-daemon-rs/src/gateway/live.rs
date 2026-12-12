use super::Gateway;
use crate::voice::handoff::TranscriptEntry;

use crate::ids::new_session_uuid;
use crate::wire::gateway::RealtimeVoiceInitialItem;
use anyhow::{Context, Result, bail, ensure};
use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use std::collections::{HashSet, VecDeque};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::{mpsc, oneshot};
use tokio::time::{Instant, timeout};
use tokio_tungstenite::{
    MaybeTlsStream, WebSocketStream, connect_async,
    tungstenite::{Message, client::IntoClientRequest},
};
use tokio_util::sync::CancellationToken;

const EVENTS: &str = "x-llm-router-live-events";
const RECEIPT: Duration = Duration::from_secs(18);
type Socket = WebSocketStream<MaybeTlsStream<tokio::net::TcpStream>>;

pub(super) enum Handoff {
    Request {
        scope: String,
        input: String,
        transcript: Vec<TranscriptEntry>,
    },
    Tail(Vec<TranscriptEntry>),
}

pub(super) struct Live {
    pub id: String,
    pub sdp: String,
    url: String,
    key: String,
}

pub(super) struct Handle {
    pub id: String,
    pub connected: CancellationToken,
    pub ready: tokio::sync::watch::Receiver<bool>,
    pub stop: CancellationToken,
    pub commands: mpsc::Sender<Append>,
    pub closed: tokio::sync::watch::Receiver<Option<bool>>,
}

pub(super) struct Append {
    pub kind: &'static str,
    pub content: String,
    pub delegation: Option<String>,
    pub receipt: Option<oneshot::Sender<()>>,
}

fn history(instructions: &str, items: &[RealtimeVoiceInitialItem]) -> Vec<Value> {
    let mut budget = 8192usize.saturating_sub(instructions.len() + 12);
    let mut input = Vec::new();
    for item in items.iter().rev().take(127) {
        if budget <= 12 {
            break;
        }
        budget -= 12;
        let text = &item.text[item
            .text
            .ceil_char_boundary(item.text.len().saturating_sub(budget))..];
        if text.trim().is_empty() {
            break;
        }
        budget -= text.len();
        let kind = match item.role {
            crate::wire::gateway::RealtimeVoiceRole::Assistant => "output_text",
            _ => "input_text",
        };
        input
            .push(json!({"type":"message","role":item.role,"content":[{"type":kind,"text":text}]}));
    }
    input.reverse();
    input
}

impl Gateway {
    pub(super) async fn create_live(
        &self,
        offer: &str,
        voice: &str,
        instructions: &str,
        items: &[RealtimeVoiceInitialItem],
    ) -> Result<Live> {
        let router = self
            .claude_settings
            .router
            .as_ref()
            .context("Voice requires llm-router inference configuration")?;
        let key = router.key()?;
        let url = format!("{}/v1/live/sessions", router.inference_base());
        let response = reqwest::Client::builder()
            .no_proxy()
            .redirect(reqwest::redirect::Policy::none())
            .timeout(Duration::from_secs(20))
            .build()?
            .post(&url).bearer_auth(&key).json(&json!({
                "session":{"model":"gpt-live-1.1","instructions":instructions,"input":history(instructions,items),
                "delegation":{"type":"client"},"audio":{"output":{"voice":voice}}},
                "transport":{"type":"webrtc","sdp":offer}
            })).send().await?;
        ensure!(
            response.status() == reqwest::StatusCode::CREATED,
            "GPT Live creation failed ({})",
            response.status()
        );
        let answer: Value = response.json().await?;
        let id = field(&answer["session"], "id")?;
        ensure!(
            id.starts_with("rtc_")
                && id.len() <= 256
                && id
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-')),
            "Invalid Live session identity"
        );
        ensure!(
            answer["transport"]["type"] == "webrtc",
            "Expected WebRTC answer"
        );
        Ok(Live {
            id: id.into(),
            sdp: field(&answer["transport"], "sdp")?.into(),
            url: format!("{}/{id}/attach", url.replacen("http", "ws", 1)),
            key,
        })
    }

    pub(super) fn launch_live(
        self: &Arc<Self>,
        live: Live,
        client: u64,
        recovery: bool,
    ) -> Result<()> {
        let (commands, rx) = mpsc::channel(32);
        let (done, closed) = tokio::sync::watch::channel(None);
        let stop = CancellationToken::new();
        let connected = CancellationToken::new();
        let (ready_tx, ready) = tokio::sync::watch::channel(false);
        if recovery {
            connected.cancel();
        }
        let id = live.id.clone();
        let handle = Handle {
            id,
            ready,
            commands,
            connected: connected.clone(),
            stop: stop.clone(),
            closed,
        };
        let gateway = Arc::clone(self);
        *self.live.lock().unwrap() = Some(handle);
        let spawned = self.voice_tasks.spawn("GPT Live", async move {
            let result = live
                .run(&gateway, client, connected, stop.clone(), rx, ready_tx)
                .await;
            let (reason, provider) = match &result {
                Ok(Some(reason)) if !(stop.is_cancelled() && reason == "close_requested") => {
                    (reason.as_str(), true)
                }
                Ok(_) => ("requested", false),
                Err(error) => {
                    tracing::warn!(%error,"GPT Live control lost");
                    ("transport_closed", false)
                }
            };
            if !gateway.is_draining() {
                gateway
                    .live_notification(
                        client,
                        &live.id,
                        "closed",
                        json!({"reason":reason,"providerClosed":provider}),
                    )
                    .await;
            }
            done.send_replace(Some(result.is_ok()));
            let mut slot = gateway.live.lock().unwrap();
            if slot.as_ref().is_some_and(|handle| handle.id == live.id) {
                *slot = None;
            }
            result.map(|_| ())
        });
        ensure!(spawned, "Gateway is stopping");
        Ok(())
    }

    pub(super) async fn live_notification(
        self: &Arc<Self>,
        client: u64,
        id: &str,
        event: &str,
        mut params: Value,
    ) {
        params["threadId"] = json!(id);
        let message = json!({"method":format!("thread/realtime/{event}"),"params":params});
        if let Some(tx) = self.clients.get(&client).map(|entry| entry.clone()) {
            let _ = self.send_json_or_drop(&tx, &message);
        }
        self.handle_voice_notification(&message).await;
    }

    pub(super) async fn stop_live(&self, id: &str) -> Result<()> {
        let mut closed = {
            let slot = self.live.lock().unwrap();
            let Some(handle) = slot.as_ref().filter(|h| h.id == id) else {
                return Ok(());
            };
            handle.stop.cancel();
            handle.closed.clone()
        };
        let success = timeout(Duration::from_secs(10), closed.wait_for(Option::is_some)).await??;
        ensure!(*success == Some(true), "Live close unconfirmed");
        Ok(())
    }

    pub(super) async fn attach_live(&self, id: &str) -> Result<()> {
        let mut ready = {
            let slot = self.live.lock().unwrap();
            let handle = slot
                .as_ref()
                .filter(|h| h.id == id)
                .context("Live session ended")?;
            handle.connected.cancel();
            handle.ready.clone()
        };
        timeout(Duration::from_secs(14), ready.wait_for(|ready| *ready))
            .await?
            .context("Live attachment failed")?;
        Ok(())
    }

    pub(super) fn queue_live(&self, id: &str, append: Append) -> Result<()> {
        let slot = self.live.lock().unwrap();
        let handle = slot
            .as_ref()
            .filter(|h| h.id == id)
            .context("Live session ended")?;
        ensure!(!handle.stop.is_cancelled(), "Live session closing");
        handle
            .commands
            .try_send(append)
            .map_err(|_| anyhow::anyhow!("Live command queue unavailable"))
    }

    pub(super) async fn connect_live(&self, id: &str, greeting: String) -> Result<()> {
        self.attach_live(id).await?;
        self.confirm_live(id, "commentary", greeting).await
    }

    pub(super) async fn confirm_live(
        &self,
        id: &str,
        kind: &'static str,
        content: String,
    ) -> Result<()> {
        let (tx, rx) = oneshot::channel();
        self.queue_live(
            id,
            Append {
                kind,
                content,
                delegation: None,
                receipt: Some(tx),
            },
        )?;
        timeout(RECEIPT, rx)
            .await?
            .context("Live command unconfirmed")
    }
}

fn field<'a>(object: &'a Value, name: &str) -> Result<&'a str> {
    object[name]
        .as_str()
        .filter(|s| !s.is_empty())
        .with_context(|| format!("Missing Live {name}"))
}

async fn read(socket: &mut Socket) -> Result<Option<Value>> {
    while let Some(frame) = socket.next().await {
        match frame {
            Ok(Message::Text(text)) => return Ok(Some(serde_json::from_str(&text)?)),
            Ok(Message::Close(_)) | Err(_) => break,
            Ok(Message::Pong(_)) => return Ok(Some(json!({"type":"pong"}))),
            _ => {}
        }
    }
    Ok(None)
}

impl Live {
    async fn attach(&self) -> Result<Socket> {
        let mut request = self.url.as_str().into_client_request()?;
        request.headers_mut().insert(EVENTS, "turns".parse()?);
        request
            .headers_mut()
            .insert("authorization", format!("Bearer {}", self.key).parse()?);
        let (mut socket, response) = connect_async(request)
            .await
            .map_err(|_| anyhow::anyhow!("Live attachment failed"))?;
        ensure!(
            response.headers().get(EVENTS).is_some_and(|h| h == "turns"),
            "Live turn events unavailable"
        );
        loop {
            let event = read(&mut socket)
                .await?
                .context("Live closed before start")?;
            if event["type"] == "info" || event["type"] == "pong" {
                continue;
            }
            ensure!(
                event["type"] == "session.started" && event["session"]["id"] == self.id,
                "Live session mismatch or rejected"
            );
            return Ok(socket);
        }
    }

    async fn reconnect(&self) -> Result<Socket> {
        timeout(Duration::from_secs(12), async {
            for delay in [0, 300, 1000, 2000] {
                tokio::time::sleep(Duration::from_millis(delay)).await;
                if let Ok(Ok(socket)) = timeout(Duration::from_secs(6), self.attach()).await {
                    return Ok(socket);
                }
            }
            bail!("Live could not attach to the negotiated session")
        })
        .await?
    }

    async fn run(
        &self,
        gateway: &Arc<Gateway>,
        client: u64,
        connected: CancellationToken,
        stop: CancellationToken,
        mut commands: mpsc::Receiver<Append>,
        ready: tokio::sync::watch::Sender<bool>,
    ) -> Result<Option<String>> {
        tokio::select! {
            _=stop.cancelled()=>return Ok(None),
            ready=timeout(Duration::from_secs(90),connected.cancelled())=>ready.context("Live media never connected")?,
        }
        let mut socket = tokio::select! {
            _=stop.cancelled()=>return Ok(None),
            connected=self.reconnect()=>connected?,
        };
        ready.send_replace(true);
        let (handoffs, mut work) = mpsc::channel(8);
        let owner = gateway.clone();
        let id = self.id.clone();
        ensure!(
            gateway.voice_tasks.spawn("Live delegations", async move {
                while let Some(handoff) = work.recv().await {
                    owner.start_voice_handoff(&id, handoff).await;
                }
                Ok(())
            }),
            "Gateway is stopping"
        );
        let mut events = Events::default();
        let mut pending: Option<(String, Instant, Append)> = None;
        let mut closing = None;
        let mut idle = Instant::now() + Duration::from_secs(45);
        let mut ping = false;
        loop {
            let deadline = closing
                .or_else(|| pending.as_ref().map(|p| p.1))
                .unwrap_or(idle);
            tokio::select! {
                biased;
                _=stop.cancelled(),if closing.is_none()=>{
                    closing=Some(Instant::now()+Duration::from_secs(7));
                    send(&mut socket,json!({"type":"session.close","event_id":new_session_uuid()})).await?;
                }
                _=tokio::time::sleep_until(deadline)=>{
                    ensure!(closing.is_none(),"Live close unconfirmed");
                    ensure!(pending.is_none(),"Live append delivery uncertain");
                    if ping {drop(socket);socket=self.reconnect().await?;ping=false;}
                    else {timeout(Duration::from_secs(3),socket.send(Message::Ping(vec![]))).await??;ping=true;}
                    idle=Instant::now()+Duration::from_secs(45);
                }
                command=commands.recv(),if pending.is_none() && closing.is_none()=>{
                    let mut command=command.context("Live writer released")?;
                    if command.receipt.as_ref().is_some_and(|tx|tx.is_closed()){continue}
                    let id=write_piece(&mut socket,&mut command).await?;
                    pending=Some((id,Instant::now()+RECEIPT,command));
                }
                event=read(&mut socket)=>{
                    let Some(event)=event? else {
                        ensure!(closing.is_none(),"Live disconnected before close receipt");
                        if pending.take().is_some(){
                            gateway.live_notification(client,&self.id,"error",json!({"terminal":false,"message":"Live update delivery uncertain"})).await;
                        }
                        drop(socket);
                        socket=self.reconnect().await?;
                        ping=false;
                        idle=Instant::now()+Duration::from_secs(45);
                        continue
                    };
                    idle=Instant::now()+Duration::from_secs(45);
                    ping=false;
                    match field(&event,"type")? {
                        "session.closed"=>{
                            let reason=field(&event,"reason")?.to_owned();
                            if closing.is_some() && !events.transcript.is_empty() && !gateway.is_draining() {
                                handoffs.try_send(Handoff::Tail(events.transcript.into())).map_err(|_|anyhow::anyhow!("Live transcript tail queue full"))?;
                            }
                            return Ok(Some(reason))
                        },
                        kind if kind.ends_with(".appended") || kind=="error"=>{
                            if !pending.as_ref().is_some_and(|p|event["client_event_id"]==p.0){
                                ensure!(kind!="error","Live reported an uncorrelated failure");
                                continue
                            }
                            let (_,_,mut command)=pending.take().context("Missing Live command")?;
                            if kind=="error" {
                                gateway.live_notification(client,&self.id,"error",json!({"terminal":false,"message":"GPT Live rejected a voice update"})).await;
                                continue
                            }
                            ensure!(kind==format!("session.{}.appended",command.kind),"Live receipt mismatch");
                            if command.content.is_empty(){
                                if let Some(tx)=command.receipt{let _=tx.send(());}
                            }else if closing.is_none() && !command.receipt.as_ref().is_some_and(|tx|tx.is_closed()){
                                let id=write_piece(&mut socket,&mut command).await?;
                                pending=Some((id,Instant::now()+RECEIPT,command));
                            }
                        }
                        _=>if let Some((name,params))=events.translate(&event,&handoffs)? {
                            gateway.live_notification(client,&self.id,name,params).await;
                        }
                    }
                }
            }
        }
    }
}

async fn send(socket: &mut Socket, event: Value) -> Result<()> {
    timeout(
        Duration::from_secs(3),
        socket.send(Message::Text(event.to_string())),
    )
    .await??;
    Ok(())
}

async fn write_piece(socket: &mut Socket, command: &mut Append) -> Result<String> {
    let id = new_session_uuid();
    let end = command.content.floor_char_boundary(500);
    let piece = command.content.drain(..end).collect::<String>();
    send(socket,json!({"type":format!("session.{}.append",command.kind),"event_id":id,"delegation_id":command.delegation,"content":piece})).await?;
    Ok(id)
}

#[derive(Default)]
struct Events {
    seen: HashSet<String>,
    transcript: VecDeque<TranscriptEntry>,
}

impl Events {
    fn translate(
        &mut self,
        event: &Value,
        handoffs: &mpsc::Sender<Handoff>,
    ) -> Result<Option<(&'static str, Value)>> {
        let kind = field(event, "type")?;
        if kind == "session.usage.updated" {
            return Ok(Some(("usage", json!({"usage":event["usage"]}))));
        }
        if !matches!(
            kind,
            "session.turn.created"
                | "session.input_transcript.delta"
                | "session.output_transcript.delta"
                | "session.turn.done"
                | "session.delegation.created"
        ) {
            return Ok(None);
        }
        let id = field(event, "event_id")?;
        ensure!(
            id.len() <= 256 && self.seen.len() < 131072,
            "Live event budget exceeded"
        );
        if !self.seen.insert(id.into()) {
            return Ok(None);
        }
        Ok(Some(match kind {
            "session.turn.created" => (
                "turn/created",
                json!({"role":field(&event["turn"],"role")?}),
            ),
            "session.turn.done" => {
                let turn = &event["turn"];
                let role = field(turn, "role")?;
                let text = turn["transcript"]
                    .as_str()
                    .context("Missing Live transcript")?;
                ensure!(
                    matches!(role, "user" | "assistant") && text.len() <= 32768,
                    "Invalid Live turn"
                );
                let line = json!({"role":role,"text":text});
                if self.transcript.len() == 32 {
                    self.transcript.pop_front();
                }
                self.transcript.push_back(TranscriptEntry {
                    role: role.to_owned(),
                    text: text.to_owned(),
                });
                ("transcript/done", line)
            }
            "session.delegation.created" => {
                let item = &event["delegation"];
                let scope = field(item, "id")?;
                ensure!(scope.len() <= 256, "Invalid Live delegation");
                if !self.seen.insert(format!("delegation:{scope}")) {
                    return Ok(None);
                }
                let mut text = Vec::new();
                for part in item["input"]
                    .as_array()
                    .context("Missing delegation input")?
                {
                    ensure!(part["type"] == "input_text", "Unexpected delegation part");
                    text.push(field(part, "text")?);
                }
                let input = text.join(" ");
                ensure!(
                    !input.trim().is_empty() && input.len() <= 32768,
                    "Invalid Live request"
                );
                handoffs
                    .try_send(Handoff::Request {
                        scope: scope.into(),
                        input,
                        transcript: self.transcript.drain(..).collect(),
                    })
                    .map_err(|_| anyhow::anyhow!("Live delegation queue full"))?;
                ("delegated", json!({"delegationId":scope}))
            }
            _ => (
                "transcript/delta",
                json!({"role":if kind=="session.input_transcript.delta"{"user"}else{"assistant"},"delta":field(event,"delta")?}),
            ),
        }))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::gateway::tests::{external_voice_session, test_client};
    use crate::test_support::TestGateway;
    use crate::wire::gateway::RealtimeVoiceRole;

    #[test]
    fn voice_history_keeps_recent_complete_utf8_with_role_specific_parts() {
        let items = [
            RealtimeVoiceInitialItem {
                role: RealtimeVoiceRole::User,
                text: "旧".repeat(9000),
            },
            RealtimeVoiceInitialItem {
                role: RealtimeVoiceRole::Assistant,
                text: "answer".into(),
            },
        ];
        let turns = history("brief", &items);
        assert_eq!(
            turns[1]["content"][0],
            json!({"type":"output_text","text":"answer"})
        );
        let text = turns[0]["content"][0]["text"].as_str().unwrap();
        assert!(text.ends_with('旧') && text.len() + 36 + 11 <= 8192);
    }

    #[test]
    fn voice_replay_never_redelegates_or_counts_both_delta_streams() {
        let (tx, mut rx) = mpsc::channel(2);
        let mut events = Events::default();
        for _ in 0..2 {
            assert!(
                events
                    .translate(
                        &json!({"type":"session.turn.delta","turn_id":"turn","delta":"Hi"}),
                        &tx
                    )
                    .unwrap()
                    .is_none()
            );
            events.translate(&json!({"type":"session.turn.done","event_id":"final","turn":{"role":"user","id":"turn","transcript":"Hi"}}),&tx).unwrap();
            events.translate(&json!({"type":"session.delegation.created","event_id":"delegated","delegation":{"id":"scope","input":[{"type":"input_text","text":"Hi"}]}}),&tx).unwrap();
        }
        let Handoff::Request {
            scope, transcript, ..
        } = rx.try_recv().unwrap()
        else {
            panic!()
        };
        assert_eq!(scope, "scope");
        assert_eq!(transcript.len(), 1);
        assert!(rx.try_recv().is_err());
        assert!(events.translate(&json!({"type":"session.turn.done","event_id":"next","turn":{"role":"user","id":"next-turn","transcript":"Hi"}}),&tx).unwrap().is_some());
    }

    #[tokio::test]
    async fn voice_attachment_waits_for_media_rejects_stale_receipts_and_closes() {
        use tokio_tungstenite::tungstenite::handshake::server::{Request, Response};
        let gateway = TestGateway::new();
        gateway.voice.seed(None, Some(external_voice_session()));
        let (tx, mut rx) = mpsc::channel(8);
        gateway.clients.insert(1, test_client(1, tx));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let live = Live {
            id: "realtime-1".into(),
            url: format!(
                "ws://{}/v1/live/sessions/realtime-1/attach",
                listener.local_addr().unwrap()
            ),
            key: "fixture".into(),
            sdp: "answer".into(),
        };
        gateway.launch_live(live, 1, false).unwrap();
        let server = async {
            let (tcp, _) = listener.accept().await.unwrap();
            let mut socket =
                tokio_tungstenite::accept_hdr_async(tcp, |req: &Request, mut resp: Response| {
                    assert_eq!(req.headers()[EVENTS], "turns");
                    assert_eq!(req.headers()["authorization"], "Bearer fixture");
                    resp.headers_mut().insert(EVENTS, "turns".parse().unwrap());
                    Ok(resp)
                })
                .await
                .unwrap();
            socket
                .send(Message::Text(
                    json!({"type":"session.started","session":{"id":"realtime-1"}}).to_string(),
                ))
                .await
                .unwrap();
            let command: Value =
                serde_json::from_str(socket.next().await.unwrap().unwrap().to_text().unwrap())
                    .unwrap();
            assert_eq!(command["type"], "session.commentary.append");
            assert!(command["delegation_id"].is_null());
            for id in [json!("stale"), command["event_id"].clone()] {
                socket
                    .send(Message::Text(
                        json!({"type":"session.commentary.appended","client_event_id":id})
                            .to_string(),
                    ))
                    .await
                    .unwrap();
            }
            let close: Value =
                serde_json::from_str(socket.next().await.unwrap().unwrap().to_text().unwrap())
                    .unwrap();
            assert_eq!(close["type"], "session.close");
            socket
                .send(Message::Text(
                    json!({"type":"session.closed","reason":"close_requested"}).to_string(),
                ))
                .await
                .unwrap();
        };
        let client = async {
            gateway.greet_voice_session(1, "session-1").await.unwrap();
            gateway.stop_voice_session(1).await.unwrap();
            assert!(rx.try_recv().is_ok());
        };
        timeout(Duration::from_secs(3), async {
            tokio::join!(server, client);
        })
        .await
        .unwrap();
    }
}
