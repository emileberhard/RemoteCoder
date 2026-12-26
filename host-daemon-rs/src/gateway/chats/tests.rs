use std::time::Duration;

use super::*;
use crate::chats::{Disposition, InputMode, InputRecord, MemberState};
use crate::gateway::AppServerActiveTurn;
use crate::test_support::{FakeControl, TestGateway};

const CHAT: &str = "chat-1";

fn selection(model: &str, effort: &str) -> Selection {
    Selection {
        provider: Harness::Codex,
        model: model.into(),
        effort: Some(effort.into()),
        route: None,
        service_tier: None,
        summary: None,
    }
}

async fn save(gateway: &TestGateway, revision: u64, selection: Selection) {
    gateway
        .chats
        .store
        .save_selection(SaveRequest {
            chat: CHAT.into(),
            cwd: "/work".into(),
            origin: Harness::Codex,
            origin_model_provider: Some("codex:openai".into()),
            request_id: format!("save-{revision}"),
            fingerprint: format!("save-{revision}"),
            expected_revision: revision,
            selection,
            target: Some("codex:openai".into()),
            switched: true,
        })
        .await
        .unwrap();
}

async fn add(gateway: &TestGateway, native: &str, harness: Harness, provider: &str) {
    gateway
        .chats
        .store
        .add_member(Member {
            native: native.into(),
            chat: CHAT.into(),
            harness,
            model_provider: Some(provider.into()),
            state: MemberState::Resumable,
            coverage: 0,
        })
        .await
        .unwrap();
}

async fn claim(gateway: &TestGateway, input: &str, turn: &str, access: &str, chosen: Selection) {
    gateway
        .chats
        .store
        .claim(InputRecord {
            chat: CHAT.into(),
            producer: "operator".into(),
            input_id: input.into(),
            fingerprint: input.into(),
            disposition: Disposition::Accepted,
            attempt: 1,
            revision: Some(1),
            member: Some(CHAT.into()),
            provider: Some(Harness::Codex),
            mode: Some(InputMode::Start),
            turn_id: Some(turn.into()),
            reason: None,
            coverage: None,
            through: None,
            retryable: false,
            access: Some(access.into()),
            account: None,
            selection: Some(chosen),
        })
        .await
        .unwrap();
}

async fn run(gateway: &TestGateway, thread: &str, turn: Option<&str>) {
    let mut core = gateway.core.lock().await;
    match turn {
        Some(turn) => {
            core.app_server_active_turns_by_thread.insert(
                thread.into(),
                AppServerActiveTurn {
                    thread_id: thread.into(),
                    turn_id: turn.into(),
                    started_at_unix_seconds: None,
                    last_seen_at_unix_seconds: 1.0,
                },
            );
        }
        None => {
            core.app_server_active_turns_by_thread.remove(thread);
        }
    }
}

async fn idle_codex(gateway: &TestGateway) -> tokio::task::JoinHandle<()> {
    let mut control = FakeControl::attach(gateway, 16).await.requests;
    let gateway = Arc::clone(gateway);
    tokio::spawn(async move {
        while let Some(raw) = control.recv().await {
            let request: Value = serde_json::from_str(&raw).unwrap();
            let result = match request["method"].as_str() {
                Some("thread/turns/list") => json!({"data":[],"nextCursor":null}),
                _ => json!({}),
            };
            if let Some(id) = request["id"].as_str()
                && let Some(reply) = gateway.control_requests.lock().unwrap().remove(id)
            {
                let _ = reply.send(Ok(result));
            }
        }
    })
}

struct PinnedChat {
    gateway: TestGateway,
    client: ClientTx,
    revision: u64,
    control: tokio::task::JoinHandle<()>,
    router: tokio::task::JoinHandle<()>,
    _key: tempfile::TempDir,
}

impl PinnedChat {
    async fn on_subscription() -> Self {
        use crate::providers::router::{Router, RouterConfig};
        use std::os::unix::fs::PermissionsExt;

        let gateway = TestGateway::new();
        std::fs::write(
            gateway.codex_home().unwrap().join("installation_id"),
            "117b9bbd-26ba-47fd-a853-86c09d2279f6",
        )
        .unwrap();
        let mut requests = FakeControl::attach(&gateway, 16).await.requests;
        let owner = Arc::clone(&gateway);
        let control = tokio::spawn(async move {
            while let Some(raw) = requests.recv().await {
                let request: Value = serde_json::from_str(&raw).unwrap();
                let efforts = json!([{"reasoningEffort":"medium"},{"reasoningEffort":"high"}]);
                let result = match request["method"].as_str() {
                    Some("thread/read") => json!({"thread":{
                        "id":CHAT,"cwd":"/work","modelProvider":"openai","model":"gpt-a",
                        "reasoningEffort":"medium","status":{"type":"idle"},"turns":[]
                    }}),
                    Some("model/list") => json!({"data":[
                        {"id":"gpt-a","model":"gpt-a","supportedReasoningEfforts":efforts},
                        {"id":"copilot/gpt-b","model":"copilot/gpt-b","modelProvider":"copilot","supportedReasoningEfforts":efforts},
                    ],"nextCursor":null}),
                    _ => json!({"data":[],"nextCursor":null}),
                };
                if let Some(id) = request["id"].as_str()
                    && let Some(reply) = owner.control_requests.lock().unwrap().remove(id)
                {
                    let _ = reply.send(Ok(result));
                }
            }
        });
        let directory = tempfile::tempdir().unwrap();
        let key = directory.path().join("key");
        std::fs::write(&key, "fixture-router-key").unwrap();
        std::fs::set_permissions(&key, std::fs::Permissions::from_mode(0o600)).unwrap();
        let (address, router) = crate::test_support::serve(axum::Router::new().route(
            "/accounts/thread-routes",
            axum::routing::get(|| async {
                axum::Json(
                    json!({"routes":{CHAT:"subscription"},"claude":[],"codex":["subscription"]}),
                )
            }),
        ))
        .await;
        gateway.set_inference_router(Arc::new(
            Router::new(Some(RouterConfig::local_for_test(address, key))).unwrap(),
        ));
        let (tx, _) = tokio::sync::mpsc::channel(16);
        Self {
            gateway,
            client: crate::gateway::tests::test_client(1, tx),
            revision: 0,
            control,
            router,
            _key: directory,
        }
    }

    async fn choose(&mut self, model: &str, effort: &str, route: Option<Value>) -> Value {
        let mut selection = json!({"provider":"codex","model":model,"effort":effort});
        if let Some(route) = route {
            selection["route"] = route;
        }
        let saved = self
            .gateway
            .save_chat_selection(
                &self.client,
                json!({
                    "threadId":CHAT,
                    "requestId":format!("pick-{}", self.revision),
                    "expectedRevision":self.revision,
                    "selection":selection,
                }),
            )
            .await
            .unwrap();
        assert_eq!(saved["status"], "saved");
        self.revision = saved["conversation"]["revision"].as_u64().unwrap();
        saved["conversation"].clone()
    }

    async fn pin(&self, route: Value) -> RpcResult {
        self.gateway
            .save_native_settings(json!({"threadId":CHAT,"route":route}))
            .await
    }

    async fn listed(&self) -> Value {
        let mut routes = json!({"routes":{CHAT:"from-the-router"}});
        assert!(self.gateway.add_switched_routes(&mut routes).await.is_ok());
        routes["routes"][CHAT].clone()
    }
}

impl Drop for PinnedChat {
    fn drop(&mut self) {
        self.control.abort();
        self.router.abort();
    }
}

fn offers_route(header: &Value) -> bool {
    header["actions"]
        .as_array()
        .unwrap()
        .contains(&json!("route"))
}

#[tokio::test]
async fn a_settings_change_keeps_the_chats_inference_route_while_its_model_can_use_it() {
    let mut chat = PinnedChat::on_subscription().await;
    assert_eq!(chat.listed().await, "from-the-router");

    let unchanged = chat.choose("gpt-a", "medium", None).await;
    assert_eq!(unchanged["switched"], false);

    let effort = chat.choose("gpt-a", "high", None).await;
    assert_eq!(effort["switched"], true);
    assert_eq!(effort["selection"]["route"], "subscription");
    assert!(offers_route(&effort));
    assert_eq!(chat.listed().await, "subscription");

    let again = chat.choose("gpt-a", "medium", None).await;
    assert_eq!(again["selection"]["route"], "subscription");

    let copilot = chat.choose("copilot/gpt-b", "medium", None).await;
    assert_eq!(copilot["selection"]["model"], "copilot/gpt-b");
    assert_eq!(copilot["selection"]["route"], Value::Null);
    assert!(!offers_route(&copilot));
    assert!(chat.pin(json!("subscription")).await.is_err());

    let back = chat.choose("gpt-a", "medium", None).await;
    assert_eq!(back["selection"]["route"], Value::Null);
}

#[tokio::test]
async fn a_switched_chat_changes_and_clears_its_own_inference_route() {
    let mut chat = PinnedChat::on_subscription().await;
    chat.choose("gpt-a", "high", None).await;

    let cleared = chat.pin(Value::Null).await.unwrap();
    assert_eq!(cleared, json!({"status":"applied","route":null}));
    assert_eq!(chat.listed().await, Value::Null);

    assert!(chat.pin(json!("unlisted")).await.is_err());
    chat.pin(json!("subscription")).await.unwrap();
    assert_eq!(chat.listed().await, "subscription");
    let kept = chat.choose("gpt-a", "medium", None).await;
    assert_eq!(kept["selection"]["route"], "subscription");

    let installed_app = chat.choose("gpt-a", "high", Some(Value::Null)).await;
    assert_eq!(installed_app["selection"]["route"], Value::Null);
}

fn route(gateway: &TestGateway, method: &str, params: Value) -> ChatRoute {
    let object = json!({"method": method, "params": params});
    gateway.chat_route(method, object.as_object().unwrap())
}

#[tokio::test]
async fn the_running_turn_reports_its_frozen_claim_while_the_next_choice_changes() {
    let gateway = TestGateway::new();
    let control = idle_codex(&gateway).await;
    save(&gateway, 0, selection("gpt-a", "high")).await;
    claim(
        &gateway,
        "input-1",
        "turn-7",
        "full-access",
        selection("gpt-a", "high"),
    )
    .await;
    save(&gateway, 1, selection("gpt-b", "low")).await;
    run(&gateway, CHAT, Some("turn-7")).await;
    let header = gateway.chat_header(CHAT).await.unwrap();
    assert_eq!(header["selection"]["model"], "gpt-b");
    assert_eq!(
        header["active"],
        json!({"turnId":"turn-7","provider":"codex","model":"gpt-a","effort":"high"})
    );
    assert!(
        header["actions"]
            .as_array()
            .unwrap()
            .contains(&json!("compact"))
    );
    add(&gateway, "claude_member", Harness::Claude, "claude:claude").await;
    let header = gateway.chat_header(CHAT).await.unwrap();
    assert!(
        !header["actions"]
            .as_array()
            .unwrap()
            .contains(&json!("compact"))
    );
    control.abort();
}

#[tokio::test]
async fn native_operations_follow_the_origin_and_unrouted_methods_never_reach_a_member() {
    let gateway = TestGateway::new();
    save(&gateway, 0, selection("gpt-a", "high")).await;
    let refused = |route: ChatRoute| matches!(route, ChatRoute::Refuse(_));
    let chat = json!({"threadId": CHAT});
    let unchanged = |method| matches!(route(&gateway, method, chat.clone()), ChatRoute::Unchanged);
    assert!(unchanged("thread/compact/start"));
    assert!(refused(route(&gateway, "thread/delete", chat.clone())));
    assert!(refused(route(&gateway, "thread/rollback", chat.clone())));
    add(&gateway, "claude_member", Harness::Claude, "claude:claude").await;
    assert!(refused(route(
        &gateway,
        "thread/compact/start",
        chat.clone()
    )));
    assert!(unchanged("edits/read"));
    assert!(refused(route(
        &gateway,
        "edits/read",
        json!({"threadId":"claude_member"})
    )));
    assert!(refused(route(
        &gateway,
        "thread/unsubscribe",
        json!({"threadId":"plain","sourceThreadIds":["claude_member"]})
    )));
    assert!(refused(route(
        &gateway,
        "thread/unknown",
        json!({"futureThreadId":"claude_member"})
    )));
    for (method, params) in [
        (
            "calls/request",
            json!({"conversationThreadId":"claude_member"}),
        ),
        (
            "agent/conversation/items",
            json!({"threadId":"claude_member"}),
        ),
        ("thread/unsubscribe", json!({"threadId":"plain"})),
    ] {
        assert!(matches!(
            route(&gateway, method, params),
            ChatRoute::Unchanged
        ));
    }
    assert!(matches!(
        route(
            &gateway,
            "turn/interrupt",
            json!({"threadId":"claude_member"})
        ),
        ChatRoute::Owned(_)
    ));
}

#[tokio::test]
async fn switched_codex_replay_keeps_the_native_sender_proof() {
    use crate::agents::jobs::store::inputs::{Form, Source};
    use crate::notifications::history::{NotificationOrigin, ReplayRequest};
    let gateway = TestGateway::new();
    save(&gateway, 0, selection("gpt-a", "high")).await;
    let member = "019e0b6a-b5cb-7b62-bd89-4c58f82fd1a7";
    add(&gateway, member, Harness::Codex, "codex:other").await;
    let target = gateway.agent_conversation(member).unwrap();
    gateway
        .jobs
        .store()
        .await
        .unwrap()
        .remote_input(
            &target,
            "delivery",
            "Review",
            "peer",
            Source {
                thread_id: "sender".into(),
                form: Form::Prompt,
            },
        )
        .await;
    let mut item = json!({"type":"userMessage","id":"i","clientId":"delivery","content":[{"type":"text","text":"Review"}]});
    let notification =
        json!({"method":"item/completed","params":{"threadId":member,"turnId":"t","item":item}});
    gateway
        .record_agent_notification(
            &notification.to_string(),
            NotificationOrigin::Control { opened_after: 0 },
        )
        .await
        .unwrap();
    let now = crate::time::unix_seconds();
    let request = ReplayRequest::from_params(Some(&json!({"threadId":CHAT})));
    let replay = gateway
        .core
        .lock()
        .await
        .notification_history
        .replay(&request, now)
        .into_wire(now);
    let params = &replay["notifications"][0]["message"]["params"];
    assert_eq!(params["threadId"], CHAT);
    assert_eq!(
        params["item"]["rcInput"]["agent"]["sender"]["threadId"],
        "sender"
    );
    assert!(gateway.project_inputs(member, &mut item).await);
    assert_eq!(params["item"], item);
}

#[tokio::test]
async fn questions_resolve_to_exactly_one_codex_execution() {
    let gateway = TestGateway::new();
    save(&gateway, 0, selection("gpt-a", "high")).await;
    add(&gateway, "claude_member", Harness::Claude, "claude:claude").await;
    assert_eq!(gateway.question_thread("plain").await.unwrap(), "plain");
    assert_eq!(gateway.question_thread(CHAT).await.unwrap(), CHAT);
    assert!(gateway.question_thread("claude_member").await.is_err());
    add(&gateway, "thread-b", Harness::Codex, "codex:other").await;
    assert!(gateway.question_thread(CHAT).await.is_err());
    assert_eq!(
        gateway.question_thread("thread-b").await.unwrap(),
        "thread-b"
    );
}

#[tokio::test]
async fn read_only_turns_scope_agent_tools_and_unknown_activity_stays_read_only() {
    let gateway = TestGateway::new();
    let control = idle_codex(&gateway).await;
    save(&gateway, 0, selection("gpt-a", "high")).await;
    assert_eq!(gateway.read_only_turn_root(CHAT).await.unwrap(), None);
    claim(
        &gateway,
        "input-1",
        "turn-7",
        submit::READ_ONLY,
        selection("gpt-a", "high"),
    )
    .await;
    claim(
        &gateway,
        "input-2",
        "turn-8",
        "full-access",
        selection("gpt-a", "high"),
    )
    .await;
    let work = Some(std::path::PathBuf::from("/work"));
    run(&gateway, CHAT, Some("turn-7")).await;
    assert_eq!(gateway.read_only_turn_root(CHAT).await.unwrap(), work);
    run(&gateway, CHAT, Some("turn-8")).await;
    assert_eq!(gateway.read_only_turn_root(CHAT).await.unwrap(), None);
    run(&gateway, CHAT, None).await;
    assert_eq!(gateway.read_only_turn_root(CHAT).await.unwrap(), work);
    control.abort();
}

#[tokio::test]
async fn voice_tails_go_to_the_running_execution_or_the_saved_target() {
    let gateway = TestGateway::new();
    let control = idle_codex(&gateway).await;
    save(&gateway, 0, selection("gpt-a", "high")).await;
    add(&gateway, "thread-b", Harness::Codex, "codex:other").await;
    gateway
        .chats
        .store
        .save_selection(SaveRequest {
            chat: CHAT.into(),
            cwd: "/work".into(),
            origin: Harness::Codex,
            origin_model_provider: Some("codex:openai".into()),
            request_id: "save-target".into(),
            fingerprint: "save-target".into(),
            expected_revision: 1,
            selection: selection("gpt-b", "low"),
            target: Some("codex:other".into()),
            switched: true,
        })
        .await
        .unwrap();
    let tail = |member: Option<Member>| member.map(|member| member.native);
    assert_eq!(
        tail(gateway.chat_tail_member(CHAT).await.unwrap()).as_deref(),
        Some("thread-b")
    );
    run(&gateway, CHAT, Some("turn-7")).await;
    assert_eq!(
        tail(gateway.chat_tail_member(CHAT).await.unwrap()).as_deref(),
        Some(CHAT)
    );
    run(&gateway, "thread-b", Some("turn-9")).await;
    assert_eq!(tail(gateway.chat_tail_member(CHAT).await.unwrap()), None);
    control.abort();
}

#[tokio::test]
async fn completion_notifications_group_and_deduplicate_by_public_chat() {
    let gateway = TestGateway::new();
    save(&gateway, 0, selection("gpt-a", "high")).await;
    add(&gateway, "claude_member", Harness::Claude, "claude:claude").await;
    let (tx, mut rx) = tokio::sync::mpsc::channel(1);
    *gateway.apns_completion_tx.lock().await = Some(tx);
    let send = crate::gateway::turn_state::completion_alert(
        "claude_member",
        "turn:7",
        "completed",
        String::new(),
        None,
        None,
    );
    gateway.enqueue_completion_alert(send, false).await;
    let send = rx.try_recv().unwrap();
    assert_eq!(send.collapse_id, CHAT);
    assert_eq!(send.payload["sessionID"], CHAT);
    assert_eq!(send.payload["eventID"], format!("{CHAT}:turn:7"));
}

#[tokio::test]
async fn unreadable_delivery_is_visible_without_queue_entries_and_never_resent() {
    let gateway = TestGateway::new();
    let control = idle_codex(&gateway).await;
    save(&gateway, 0, selection("gpt-a", "high")).await;
    claim(
        &gateway,
        "uncertain",
        "unused",
        "full-access",
        selection("gpt-a", "high"),
    )
    .await;
    let store = &gateway.chats.store;
    let mut held = store
        .input(CHAT, "operator", "uncertain")
        .await
        .unwrap()
        .unwrap();
    held.disposition = Disposition::Unknown;
    held.turn_id = None;
    held.reason = Some(crate::chats::store::EVIDENCE_UNAVAILABLE.into());
    store.update_input(&held).await.unwrap();
    let header = gateway.chat_header(CHAT).await.unwrap();
    assert_eq!(header["inputHold"]["inputId"], "uncertain");
    let later = gateway
        .submit_input(CHAT, "operator", submit::test_request(CHAT, "later"))
        .await
        .unwrap()
        .reply;
    assert_eq!(later["disposition"], "wait");
    assert_eq!(later["reason"], "evidenceUnavailable");
    assert_eq!(later["message"], header["inputHold"]["message"]);
    assert!(
        store
            .input(CHAT, "operator", "later")
            .await
            .unwrap()
            .is_none()
    );
    assert_eq!(store.input_hold(CHAT).await.unwrap(), Some(held));
    control.abort();
}

#[tokio::test]
async fn only_a_missing_native_thread_releases_a_held_first_start() {
    let gateway = TestGateway::new();
    save(&gateway, 0, selection("gpt-a", "high")).await;
    let store = &gateway.chats.store;
    store
        .add_member(Member {
            chat: CHAT.into(),
            native: "fresh".into(),
            harness: Harness::Codex,
            model_provider: Some("codex:other".into()),
            state: MemberState::Minted,
            coverage: 0,
        })
        .await
        .unwrap();
    claim(
        &gateway,
        "held",
        "unused",
        "full-access",
        selection("gpt-a", "high"),
    )
    .await;
    let mut held = store
        .input(CHAT, "operator", "held")
        .await
        .unwrap()
        .unwrap();
    held.disposition = Disposition::Unknown;
    held.member = Some("fresh".into());
    held.turn_id = None;
    held.reason = Some(crate::chats::store::EVIDENCE_UNAVAILABLE.into());
    store.update_input(&held).await.unwrap();
    let mut control = FakeControl::attach(&gateway, 8).await.requests;
    let answer = async {
        for message in ["thread not loaded: fresh", "thread not found: fresh"] {
            for method in ["thread/input/acceptance/read", "thread/read"] {
                let request: Value = serde_json::from_str(&control.recv().await.unwrap()).unwrap();
                assert_eq!(request["method"], method);
                let error = json!({"code":-32600,"message":message});
                gateway
                    .control_requests
                    .lock()
                    .unwrap()
                    .remove(request["id"].as_str().unwrap())
                    .unwrap()
                    .send(Err(error))
                    .unwrap();
            }
        }
        for method in ["thread/delete", "thread/turns/list"] {
            let request: Value = serde_json::from_str(&control.recv().await.unwrap()).unwrap();
            assert_eq!(request["method"], method);
            gateway
                .control_requests
                .lock()
                .unwrap()
                .remove(request["id"].as_str().unwrap())
                .unwrap()
                .send(Ok(json!({"data":[]})))
                .unwrap();
        }
    };
    let check = async {
        assert!(gateway.recheck_hold(CHAT).await.unwrap());
        assert!(store.is_secondary_member("fresh"));
        assert!(!gateway.recheck_hold(CHAT).await.unwrap());
        assert!(!store.is_secondary_member("fresh"));
    };
    tokio::time::timeout(std::time::Duration::from_secs(5), async {
        tokio::join!(check, answer)
    })
    .await
    .unwrap();
    let final_receipt = store
        .input(CHAT, "operator", "held")
        .await
        .unwrap()
        .unwrap();
    assert_eq!(final_receipt.disposition, Disposition::Unknown);
    assert_eq!(
        final_receipt.reason.as_deref(),
        Some(crate::chats::store::INACTIVE_UNKNOWN)
    );
    assert!(!final_receipt.retryable);
}

#[tokio::test]
async fn a_directly_accepted_input_cannot_be_queued_again() {
    let gateway = TestGateway::new();
    let chosen = selection("gpt-a", "high");
    save(&gateway, 0, chosen.clone()).await;
    claim(&gateway, "sent", "turn-1", "full-access", chosen).await;
    let error = gateway
        .chat_queue_rpc(
            CHAT,
            "thread/queue/add",
            &json!({"clientUserMessageId":"sent","input":[{"type":"text","text":"changed"}]}),
        )
        .await
        .unwrap_err();
    assert_eq!(error.code, RpcCode::Conflict);
    let list = gateway
        .chat_queue_rpc(CHAT, "thread/queue/list", &json!({}))
        .await
        .unwrap();
    assert_eq!(list["data"], json!([]));
}

#[tokio::test]
async fn start_now_retries_a_proven_refusal_after_a_model_change() {
    let directory = tempfile::tempdir().unwrap();
    let gateway = TestGateway::with_native_runtime(directory.path());
    let mut control = FakeControl::attach(&gateway, 32).await.requests;
    *gateway.control_init_result.lock().await = Some(json!({}));
    let responder = {
        let gateway = Arc::clone(&gateway);
        tokio::spawn(async move {
            let mut starts = Vec::new();
            while let Some(raw) = control.recv().await {
                let request: Value = serde_json::from_str(&raw).unwrap();
                let result = match request["method"].as_str().unwrap() {
                    "thread/turns/list" | "thread/items/list" => {
                        Ok(json!({"data":[],"nextCursor":null}))
                    }
                    "thread/read" | "thread/resume" => {
                        Ok(json!({"thread":{"id":CHAT,"cwd":"/work","status":{"type":"idle"}}}))
                    }
                    "turn/start" => {
                        starts.push(request["params"].clone());
                        if starts.len() == 1 {
                            Err(json!({"code":-32602,"message":"model unavailable"}))
                        } else {
                            Ok(json!({"turn":{"id":"recovered","status":"inProgress","items":[]}}))
                        }
                    }
                    _ => Ok(json!({})),
                };
                if let Some(id) = request["id"].as_str()
                    && let Some(reply) = gateway.control_requests.lock().unwrap().remove(id)
                {
                    let _ = reply.send(result);
                }
                if starts.len() == 2 {
                    return starts;
                }
            }
            starts
        })
    };
    save(&gateway, 0, selection("first", "high")).await;
    gateway
        .chat_queue_rpc(
            CHAT,
            "thread/queue/add",
            &json!({
                "clientUserMessageId":"queued", "input":[{"type":"text","text":"follow up"}]
            }),
        )
        .await
        .unwrap();
    let params = json!({"queuedSubmissionId":"queued"});
    assert!(
        gateway
            .chat_queue_rpc(CHAT, "thread/queue/start", &params)
            .await
            .is_err()
    );
    let refused = gateway
        .chats
        .store
        .input(CHAT, "queue", "queued")
        .await
        .unwrap()
        .unwrap();
    assert_eq!(refused.disposition, Disposition::NotStarted);
    assert!(!refused.retryable);
    let list = gateway
        .chat_queue_rpc(CHAT, "thread/queue/list", &json!({}))
        .await
        .unwrap();
    assert!(list["hold"].is_object());
    save(&gateway, 1, selection("second", "high")).await;
    let result = gateway
        .chat_queue_rpc(CHAT, "thread/queue/start", &params)
        .await
        .unwrap();
    assert_eq!(result["turn"]["id"], "recovered");
    let starts = responder.await.unwrap();
    assert_eq!(starts[0]["model"], "first");
    assert_eq!(starts[1]["model"], "second");
    assert_eq!(starts[1]["clientUserMessageId"], "queued#2");
    let list = gateway
        .chat_queue_rpc(CHAT, "thread/queue/list", &json!({}))
        .await
        .unwrap();
    assert_eq!(list["data"], json!([]));
}

#[tokio::test]
async fn a_codex_list_page_is_topped_up_past_hidden_members() {
    let gateway = TestGateway::new();
    save(&gateway, 0, selection("gpt-a", "high")).await;
    add(&gateway, "hidden-a", Harness::Codex, "codex:openai").await;
    add(&gateway, "hidden-b", Harness::Codex, "codex:openai").await;
    let params = json!({"limit":1,"sortKey":"updated_at","includeCompletionTimes":true});
    let mut untouched = json!({"data":[{"id":"visible"}],"nextCursor":"c1"});
    assert!(
        !gateway
            .fill_codex_chat_list(&params, &mut untouched)
            .await
            .unwrap()
    );
    assert_eq!(
        untouched,
        json!({"data":[{"id":"visible"}],"nextCursor":"c1"})
    );
    let mut control = FakeControl::attach(&gateway, 4).await.requests;
    let answer = async {
        let mut asked = Vec::new();
        for (row, next, completed) in [("hidden-b", "c2", 2), ("visible", "c3", 3)] {
            let request: Value = serde_json::from_str(&control.recv().await.unwrap()).unwrap();
            assert_eq!(request["method"], "thread/list");
            asked.push(request["params"].clone());
            gateway
                .control_requests
                .lock()
                .unwrap()
                .remove(request["id"].as_str().unwrap())
                .unwrap()
                .send(Ok(json!({
                    "data":[{"id":row}],
                    "nextCursor":next,
                    "completionTimes":{row:completed},
                    "readStates":{row:{"revision":next}},
                })))
                .unwrap();
        }
        asked
    };
    let mut page = json!({
        "data":[{"id":"hidden-a"}],
        "nextCursor":"c1",
        "completionTimes":{"hidden-a":1},
        "readStates":{"hidden-a":{"revision":"c1"}},
    });
    let (filled, asked) = tokio::time::timeout(std::time::Duration::from_secs(5), async {
        tokio::join!(gateway.fill_codex_chat_list(&params, &mut page), answer)
    })
    .await
    .unwrap();
    assert!(filled.unwrap());
    assert_eq!(
        page,
        json!({
            "data":[{"id":"visible"}],
            "nextCursor":"c3",
            "completionTimes":{"visible":3},
            "readStates":{"visible":{"revision":"c3"}},
        })
    );
    assert_eq!(
        asked,
        [
            json!({"limit":1,"sortKey":"updated_at","includeCompletionTimes":true,"cursor":"c1"}),
            json!({"limit":1,"sortKey":"updated_at","includeCompletionTimes":true,"cursor":"c2"}),
        ]
    );
}

struct FollowUp {
    stub: crate::providers::claude::restart::test_support::StubClaude,
    gateway: Arc<Gateway>,
    agent: Arc<crate::providers::claude::ClaudeSupervisor>,
    codex: tokio::sync::mpsc::UnboundedReceiver<(String, Value)>,
    _tasks: [tokio_util::task::AbortOnDropHandle<()>; 2],
}

impl FollowUp {
    const CLAUDE: &str = crate::providers::claude::restart::test_support::THREAD;

    async fn after(first: &str) -> (Self, String) {
        Self::start(first, crate::test_support::ClaudeCliMode::HoldsFollowUp).await
    }

    async fn start(first: &str, mode: crate::test_support::ClaudeCliMode) -> (Self, String) {
        let mut stub = crate::providers::claude::restart::test_support::StubClaude::with_mode(mode);
        stub.settings.enabled = true;
        let (gateway, agent, ingress) = crate::gateway::tests::claude_gateway(&stub);
        let mut control = FakeControl::attach(&gateway, 64).await.requests;
        *gateway.control_init_result.lock().await = Some(json!({}));
        let (log, codex) = tokio::sync::mpsc::unbounded_channel();
        let owner = Arc::clone(&gateway);
        let responder = tokio::spawn(async move {
            while let Some(raw) = control.recv().await {
                let request: Value = serde_json::from_str(&raw).unwrap();
                let method = request["method"].as_str().unwrap().to_owned();
                let result = match method.as_str() {
                    "thread/start" => json!({"thread":{"id":"codex-member"}}),
                    "turn/start" => {
                        json!({"turn":{"id":"codex-turn","status":"inProgress","items":[]}})
                    }
                    "thread/turns/list" | "thread/items/list" => {
                        json!({"data":[],"nextCursor":null})
                    }
                    _ => json!({}),
                };
                let _ = log.send((method, request["params"].clone()));
                if let Some(id) = request["id"].as_str()
                    && let Some(reply) = owner.control_requests.lock().unwrap().remove(id)
                {
                    let _ = reply.send(Ok(result));
                }
            }
        });
        let chat = Self {
            stub,
            gateway,
            agent,
            codex,
            _tasks: [ingress, tokio_util::task::AbortOnDropHandle::new(responder)],
        };
        chat.choose(0, Harness::Claude, "opus", "claude:claude")
            .await;
        let started = chat
            .submit("first", first, crate::chats::IfActive::Queue, None)
            .await;
        assert_eq!(started["disposition"], "accepted", "{started}");
        (chat, started["turnId"].as_str().unwrap().to_owned())
    }

    async fn choose(&self, revision: u64, provider: Harness, model: &str, target: &str) {
        self.gateway
            .chats
            .store
            .save_selection(SaveRequest {
                chat: Self::CLAUDE.into(),
                cwd: self.stub.cwd.clone(),
                origin: Harness::Claude,
                origin_model_provider: Some("claude:claude".into()),
                request_id: format!("save-{revision}"),
                fingerprint: format!("save-{revision}"),
                expected_revision: revision,
                selection: Selection {
                    provider,
                    ..selection(model, "high")
                },
                target: Some(target.into()),
                switched: true,
            })
            .await
            .unwrap();
    }

    async fn submit(
        &self,
        id: &str,
        text: &str,
        if_active: crate::chats::IfActive,
        turn: Option<&str>,
    ) -> Value {
        let mut request = submit::SubmitRequest::new(
            Self::CLAUDE,
            id,
            json!([{"type":"text","text":text}]),
            if_active,
        );
        request.expected_turn_id = turn.map(str::to_owned);
        self.gateway
            .submit_input(Self::CLAUDE, "operator", request)
            .await
            .unwrap()
            .settled()
            .await
    }

    async fn steer_late(&self, turn: &str) {
        let steered = self
            .submit(
                "steer",
                "late steer",
                crate::chats::IfActive::Steer,
                Some(turn),
            )
            .await;
        assert_eq!(steered["disposition"], "delivered", "{steered}");
    }

    async fn switch_while_claude_holds_work(&self) {
        self.agent
            .side_question(Self::CLAUDE, "taken")
            .await
            .unwrap();
        self.agent.wait_for_notification_ingress().await.unwrap();
        assert_eq!(self.agent.active_turn_id(Self::CLAUDE).await, None);
        self.choose(1, Harness::Codex, "gpt-a", "codex:openai")
            .await;
        let early = self
            .submit("next", "next", crate::chats::IfActive::Queue, None)
            .await;
        assert_eq!(
            (early["disposition"].as_str(), early["reason"].as_str()),
            (Some("wait"), Some("busy")),
            "{early}"
        );
        self.gateway.start_chat_queue();
        self.gateway
            .chat_queue_rpc(
                Self::CLAUDE,
                "thread/queue/add",
                &json!({"clientUserMessageId":"queued","input":[{"type":"text","text":"next"}]}),
            )
            .await
            .unwrap();
    }

    async fn handed_to_codex(&mut self) -> String {
        let mut injected = String::new();
        loop {
            let (method, params) = self.codex.recv().await.unwrap();
            match method.as_str() {
                "thread/inject_items" => injected.push_str(&params["items"].to_string()),
                "turn/start" => return injected,
                _ => {}
            }
        }
    }
}

#[tokio::test]
async fn a_claude_effort_change_still_allows_outage_recovery() {
    let (chat, _) = FollowUp::start("first", crate::test_support::ClaudeCliMode::Outage).await;
    chat.gateway
        .claude_recovery_ready
        .store(true, std::sync::atomic::Ordering::Release);
    chat.gateway.start_outage_driver().unwrap();
    chat.stub.wait_for_outage_to_end().await;
    chat.gateway.stop().await.unwrap();
    assert_eq!(chat.stub.log("received.jsonl").len(), 2);
}

#[tokio::test]
async fn a_steer_taken_after_the_final_reply_reaches_the_next_model_with_its_answer() {
    let (mut chat, turn) = FollowUp::after("first").await;
    chat.steer_late(&turn).await;
    chat.switch_while_claude_holds_work().await;
    chat.agent
        .side_question(FollowUp::CLAUDE, "answer")
        .await
        .unwrap();
    let handed = chat.handed_to_codex().await;
    let places = ["final reply", "late steer", "follow-up answer"].map(|text| {
        handed
            .find(text)
            .unwrap_or_else(|| panic!("{text}: {handed}"))
    });
    assert!(places.is_sorted(), "{handed}");
    chat.agent.stop_all().await;
}

#[tokio::test]
async fn a_background_result_that_follows_a_reply_is_answered_before_the_next_model_starts() {
    let (mut chat, _) = FollowUp::after("background result").await;
    chat.switch_while_claude_holds_work().await;
    chat.agent
        .side_question(FollowUp::CLAUDE, "answer")
        .await
        .unwrap();
    let handed = chat.handed_to_codex().await;
    assert!(handed.contains("follow-up answer"), "{handed}");
    chat.agent.stop_all().await;
}

#[tokio::test]
async fn a_claude_that_exits_with_an_unhandled_steer_releases_the_chat() {
    let (mut chat, turn) = FollowUp::after("first").await;
    chat.steer_late(&turn).await;
    chat.switch_while_claude_holds_work().await;
    assert!(
        chat.agent
            .side_question(FollowUp::CLAUDE, "exit")
            .await
            .is_err()
    );
    let handed = chat.handed_to_codex().await;
    assert!(
        handed.contains("final reply") && !handed.contains("late steer"),
        "{handed}"
    );
    chat.agent.stop_all().await;
}

#[tokio::test]
async fn only_a_steer_missing_from_the_transcript_becomes_unknown_while_claude_is_busy() {
    for taken in [false, true] {
        let (chat, turn) = FollowUp::after("first").await;
        chat.steer_late(&turn).await;
        if taken {
            chat.agent
                .side_question(FollowUp::CLAUDE, "answer")
                .await
                .unwrap();
        } else {
            let activity = chat.agent.input_activity(FollowUp::CLAUDE).await;
            assert!(!activity.accepts_start(), "{activity:?}");
        }
        chat.gateway
            .settle_unhandled(FollowUp::CLAUDE, FollowUp::CLAUDE, vec!["steer".into()])
            .await
            .unwrap();
        let steer = chat
            .gateway
            .chats
            .store
            .input(FollowUp::CLAUDE, "operator", "steer")
            .await
            .unwrap()
            .unwrap();
        let expected = if taken {
            (Disposition::Delivered, None)
        } else {
            (
                Disposition::Unknown,
                Some(crate::chats::store::INACTIVE_UNKNOWN),
            )
        };
        assert_eq!((steer.disposition, steer.reason.as_deref()), expected);
        chat.agent.stop_all().await;
    }
}

const CODEX_CHAT: &str = "019e0b6a-b5cb-7b62-bd89-4c58f82fd1a5";
const CODEX_MEMBER: &str = "019e0b6a-b5cb-7b62-bd89-4c58f82fd1a6";
const CHILD: &str = "019e0b6a-b5cb-7b62-bd89-4c58f82fd1a7";

async fn switched_with_member(gateway: &TestGateway) {
    let store = &gateway.chats.store;
    store
        .save_selection(SaveRequest {
            chat: CODEX_CHAT.into(),
            cwd: "/work".into(),
            origin: Harness::Codex,
            origin_model_provider: Some("codex:openai".into()),
            request_id: "save".into(),
            fingerprint: "save".into(),
            expected_revision: 0,
            selection: selection("gpt-b", "high"),
            target: Some("codex:github-copilot".into()),
            switched: true,
        })
        .await
        .unwrap();
    store
        .add_member(Member {
            native: CODEX_MEMBER.into(),
            chat: CODEX_CHAT.into(),
            harness: Harness::Codex,
            model_provider: Some("codex:github-copilot".into()),
            state: MemberState::Resumable,
            coverage: 0,
        })
        .await
        .unwrap();
}

async fn named_threads(gateway: &TestGateway) -> tokio::task::JoinHandle<()> {
    let mut control = FakeControl::attach(gateway, 16).await.requests;
    let gateway = Arc::clone(gateway);
    tokio::spawn(async move {
        while let Some(raw) = control.recv().await {
            let request: Value = serde_json::from_str(&raw).unwrap();
            let thread = &request["params"]["threadId"];
            let parent = (thread == CHILD).then_some(CODEX_MEMBER);
            let result = json!({"thread":{
                "id":thread,"name":format!("Name of {}", thread.as_str().unwrap_or_default()),
                "preview":"First prompt","source":"cli","parentThreadId":parent,
            }});
            if let Some(id) = request["id"].as_str()
                && let Some(reply) = gateway.control_requests.lock().unwrap().remove(id)
            {
                let _ = reply.send(Ok(result));
            }
        }
    })
}

#[tokio::test]
async fn a_switched_chat_is_one_live_activity_row_under_its_public_id() {
    use crate::conversation_marks::{Change, Purpose};
    use crate::gateway::live_activity::FinishedTurn;

    let gateway = TestGateway::new();
    let control = named_threads(&gateway).await;
    switched_with_member(&gateway).await;
    let host = gateway.host_identity().await.unwrap().host_id;
    let later = crate::time::unix_seconds() as i64 + 100;
    for (thread, completed_at) in [(CODEX_CHAT, later + 1), (CODEX_MEMBER, later + 12)] {
        gateway.core.lock().await.finished_turns.record(
            thread,
            FinishedTurn {
                turn_id: format!("turn-{thread}"),
                started_at: completed_at - 1,
                completed_at,
            },
        );
    }
    let mut updates = gateway.apns.live_activity_updates();
    gateway.start_live_activity().await;
    let mut content = async |matches: &dyn Fn(&crate::push::LiveActivityContent) -> bool| {
        tokio::time::timeout(
            Duration::from_secs(30),
            updates.wait_for(|update| {
                update
                    .as_ref()
                    .is_some_and(|update| matches(&update.content))
            }),
        )
        .await
        .expect("Live Activity content")
        .unwrap()
        .clone()
        .unwrap()
        .content
    };
    let mark = async |change: Change| {
        gateway.marks.update(vec![change], later).await.unwrap();
        gateway.refresh_live_activity().await;
    };

    let finished = content(&|content| content.attention_count > 0).await;
    let title = format!("Name of {CODEX_CHAT}");
    assert_eq!(finished.attention_count, 1);
    assert_eq!(finished.attention[0].thread_id, CODEX_CHAT);
    assert_eq!(finished.attention[0].title.as_deref(), Some(title.as_str()));
    assert_eq!(
        finished.attention[0].reason.completed_at(),
        Some(later + 12)
    );

    gateway
        .handle_control_text(
            json!({"method":"turn/started","params":{"threadId":CODEX_MEMBER,
                "turn":{"id":"next","status":"inProgress"}}})
            .to_string(),
            crate::gateway::tests::CONTROL,
        )
        .await;
    let running = content(&|content| content.active_task_count == 1).await;
    assert!(running.attention.is_empty());
    assert_eq!(running.running.len(), 1);
    assert_eq!(running.running[0].thread_id, CODEX_CHAT);
    assert_eq!(running.running[0].title.as_deref(), Some(title.as_str()));
    let fleet = gateway
        .fleet_live_activity(json!({"hosts":[host]}))
        .await
        .unwrap();
    assert_eq!(fleet["content"]["activeTaskSubagentCounts"], json!([0]));

    gateway
        .handle_control_text(
            json!({"method":"turn/completed","params":{"threadId":CODEX_MEMBER,
                "turn":{"id":"next","status":"completed","startedAt":later + 20,"completedAt":later + 30}}})
            .to_string(),
            crate::gateway::tests::CONTROL,
        )
        .await;
    content(&|content| content.attention_count == 1).await;
    mark(Change::MarkRead {
        thread_id: CODEX_CHAT.into(),
        through: later + 30,
    })
    .await;
    content(&|content| content.attention_count == 0).await;

    gateway.core.lock().await.finished_turns.record(
        CODEX_MEMBER,
        FinishedTurn {
            turn_id: "unread".into(),
            started_at: later + 40,
            completed_at: later + 41,
        },
    );
    gateway.refresh_live_activity().await;
    content(&|content| content.attention_count == 1).await;
    mark(Change::SetPurpose {
        thread_id: CODEX_CHAT.into(),
        purpose: Purpose::Automation,
    })
    .await;
    content(&|content| content.attention_count == 0).await;

    let task = gateway.apns_live_activity_task.lock().await.take();
    if let Some(task) = task {
        task.abort();
    }
    control.abort();
}

#[tokio::test]
async fn a_child_of_a_chats_member_folds_into_the_public_chat() {
    let gateway = TestGateway::new();
    let control = named_threads(&gateway).await;
    switched_with_member(&gateway).await;
    let child = CHILD.to_owned();
    let roots = gateway
        .agent_service()
        .thread_roots(std::slice::from_ref(&child))
        .await;
    assert_eq!(roots.get(&child).map(String::as_str), Some(CODEX_CHAT));
    control.abort();
}
