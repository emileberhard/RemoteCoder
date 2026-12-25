use super::*;

#[test]
fn health_matches_the_shared_fixture() {
    let fixture: Value = serde_json::from_str(include_str!(
        "../../../../protocol-fixtures/providers/provider-health.json"
    ))
    .unwrap();
    let health = ProviderHealth {
        codex: AgentHealth::Fallback {
            reason: CODEX_SIGN_IN_FAILED.into(),
            fallback: "copilot".into(),
        },
        claude: Some(AgentHealth::Unavailable {
            reason: "Claude Code is not signed in on mac-mini".into(),
        }),
    };

    assert_eq!(fixture["method"], PROVIDER_HEALTH_METHOD);
    assert_eq!(fixture["params"], json!({"providers": health}));
}

use crate::notifications::history::NotificationOrigin;
use crate::test_support::{FakeControl, TestGateway};

async fn reply(gateway: &Arc<Gateway>, control: &mut FakeControl, result: Value) {
    let raw = tokio::time::timeout(Duration::from_secs(2), control.requests.recv())
        .await
        .unwrap()
        .unwrap();
    let request: Value = serde_json::from_str(&raw).unwrap();
    assert_eq!(request["method"], "account/read");
    gateway
        .handle_control_text(
            json!({"id":request["id"], "result": result}).to_string(),
            NotificationOrigin::Control { opened_after: 0 },
        )
        .await;
}

#[tokio::test]
async fn native_account_evidence_drives_both_admission_and_health() {
    let gateway = TestGateway::new();
    let mut control = FakeControl::attach(&gateway, 8).await;
    *gateway.control_init_result.lock().await = Some(json!({}));
    let unknown = AgentHealth::Unavailable {
        reason: "Codex authentication availability is unknown".into(),
    };
    for (account, available, health) in [
        (json!({}), None, unknown.clone()),
        (json!({"requiresOpenaiAuth":true}), None, unknown.clone()),
        (
            json!({"requiresOpenaiAuth":true, "account":false}),
            None,
            unknown,
        ),
        (
            json!({"requiresOpenaiAuth":true, "account":null}),
            Some(false),
            AgentHealth::Unavailable {
                reason: "Codex is not signed in".into(),
            },
        ),
        (
            json!({"requiresOpenaiAuth":true, "account":{"type":"apiKey"}}),
            Some(true),
            AgentHealth::Ready,
        ),
        (
            json!({"requiresOpenaiAuth":false, "account":null}),
            Some(true),
            AgentHealth::Ready,
        ),
    ] {
        let (result, ()) = tokio::join!(
            gateway.codex_first_party_available(),
            reply(&gateway, &mut control, account)
        );
        match result {
            Ok(result) => assert_eq!(Some(result), available),
            Err(error) => {
                assert_eq!(available, None);
                assert_eq!(error.data, RpcData::RetryAfterMs(RETRY_AFTER_MS));
            }
        }
        assert_eq!(gateway.published_codex_health(), health);
    }
}

#[tokio::test]
async fn transient_control_states_keep_their_reasons_without_fallback() {
    let gateway = TestGateway::new();
    let error = gateway.codex_first_party_available().await.unwrap_err();
    assert_eq!(error.message, CODEX_NOT_RUNNING);
    assert_eq!(error.data, RpcData::RetryAfterMs(RETRY_AFTER_MS));
    let mut control = FakeControl::attach(&gateway, 8).await;
    let generation = gateway.control.current().unwrap();
    for (holds_recovery, reason) in [(false, CODEX_STARTING), (true, CODEX_AWAITING_SIGN_IN)] {
        generation.auth.lock().unwrap().holds_recovery = holds_recovery;
        let error = gateway.codex_first_party_available().await.unwrap_err();
        assert_eq!(error.message, reason);
        assert_eq!(error.data, RpcData::RetryAfterMs(RETRY_AFTER_MS));
        assert_eq!(
            gateway.published_codex_health(),
            AgentHealth::Unavailable {
                reason: reason.into()
            }
        );
        assert!(control.requests.try_recv().is_err());
    }
}

#[tokio::test]
async fn replacement_control_does_not_inherit_prior_native_authentication() {
    let gateway = TestGateway::new();
    let mut control = FakeControl::attach(&gateway, 8).await;
    *gateway.control_init_result.lock().await = Some(json!({}));
    let (result, ()) = tokio::join!(
        gateway.codex_first_party_available(),
        reply(
            &gateway,
            &mut control,
            json!({"requiresOpenaiAuth":true,"account":null})
        )
    );
    assert!(!result.unwrap());
    let _replacement = FakeControl::attach(&gateway, 8).await;
    gateway.refresh_provider_health().await;
    assert_eq!(
        gateway.published_codex_health(),
        AgentHealth::Unavailable {
            reason: "Codex authentication availability is unknown".into(),
        }
    );
    assert!(matches!(
        gateway.codex_readiness().await,
        Readiness::Unknown(_)
    ));
}

#[tokio::test]
async fn health_publication_does_not_wait_for_the_native_account_response() {
    let gateway = TestGateway::new();
    let mut control = FakeControl::attach(&gateway, 8).await;
    *gateway.control_init_result.lock().await = Some(json!({}));
    let generation = gateway.control.current().unwrap();
    gateway.spawn_native_readiness_refresh(&generation);
    let request = tokio::time::timeout(Duration::from_secs(2), control.requests.recv())
        .await
        .unwrap()
        .unwrap();
    let request: Value = serde_json::from_str(&request).unwrap();
    assert_eq!(request["method"], "account/read");
    gateway.refresh_provider_health().await;
    assert!(!gateway.control_requests.lock().unwrap().is_empty());
    assert!(matches!(
        gateway.codex_readiness().await,
        Readiness::Unknown(_)
    ));
    gateway.control.retire().await;
}

#[tokio::test]
async fn claude_uses_cached_auth_and_requires_its_supervisor_without_codex() {
    use crate::providers::claude::{ClaudeSupervisor, settings::ClaudeSettings};
    use crate::providers::codex::daemon::CodexAppServer;
    let mut home = ClaudeSettings::isolated_for_test();
    home.settings.enabled = true;
    home.settings.claude_path = "/usr/bin/true".into();
    let gateway = TestGateway::with_settings(
        Arc::new(CodexAppServer::new(
            "/usr/bin/true".into(),
            Default::default(),
        )),
        home.settings.clone(),
        Arc::new(home),
    );
    assert!(gateway.claude_first_party_available().await.is_err());
    gateway.claude_auth.refresh().await;
    assert!(gateway.claude_first_party_available().await.is_err());
    let (notifications, _rx) = tokio::sync::mpsc::channel(1);
    gateway.set_claude_agent(ClaudeSupervisor::new(
        gateway.claude_settings.clone(),
        notifications,
        gateway.journal.clone(),
        gateway.mcp_tokens.clone(),
    ));
    assert!(gateway.claude_first_party_available().await.unwrap());
    gateway.refresh_provider_health().await;
    assert_eq!(
        gateway.provider_health.published.lock().unwrap().claude,
        Some(AgentHealth::Ready)
    );
    let mut control = FakeControl::attach(&gateway, 8).await;
    *gateway.control_init_result.lock().await = Some(json!({}));
    let (available, ()) = tokio::join!(
        gateway.codex_first_party_available(),
        reply(
            &gateway,
            &mut control,
            json!({"requiresOpenaiAuth":true,"account":null})
        )
    );
    assert!(!available.unwrap());
    assert_eq!(
        gateway.published_codex_health(),
        AgentHealth::Fallback {
            reason: "Codex is not signed in".into(),
            fallback: "claude".into(),
        }
    );
}

#[tokio::test]
async fn codex_recovery_that_keeps_failing_is_named_until_it_succeeds() {
    use crate::providers::claude::settings::ClaudeSettings;
    use crate::providers::codex::daemon::CodexAppServer;
    use crate::runtime::recovery::{RecoveryJournal, RecoveryStore};
    use futures_util::{SinkExt, StreamExt};
    use tokio_tungstenite::tungstenite::Message;

    let directory = tempfile::tempdir().unwrap();
    let codex = Arc::new(CodexAppServer::new_for_test_socket(directory.path().into()));
    std::fs::create_dir_all(codex.socket_path().parent().unwrap()).unwrap();
    let listener = tokio::net::UnixListener::bind(codex.socket_path()).unwrap();
    let app_server = tokio::spawn(async move {
        loop {
            let (stream, _) = listener.accept().await.unwrap();
            tokio::spawn(async move {
                let mut socket = tokio_tungstenite::accept_async(stream).await.unwrap();
                while let Some(Ok(message)) = socket.next().await {
                    let Message::Text(raw) = message else {
                        continue;
                    };
                    let request: Value = serde_json::from_str(&raw).unwrap();
                    if let Some(id) = request.get("id") {
                        let reply = json!({"jsonrpc": "2.0", "id": id, "result": {}});
                        if socket.send(Message::Text(reply.to_string())).await.is_err() {
                            break;
                        }
                    }
                }
            });
        }
    });
    let recovery_path = directory.path().join("recovery.json");
    RecoveryStore::new(recovery_path.clone())
        .write(
            &RecoveryJournal::new(
                "generation-1".into(),
                "0123456789abcdef0123456789abcdef".into(),
                Vec::new(),
            )
            .unwrap(),
        )
        .unwrap();
    let claude = ClaudeSettings::isolated_for_test();
    let gateway = Gateway::with_state_paths(
        codex,
        claude.settings.clone(),
        crate::observability::journal::Journal::disabled(),
        Some(directory.path().join("turns.json")),
        Some(recovery_path.clone()),
        None,
    );
    let control = tokio::spawn(Arc::clone(&gateway).codex_control_loop());
    let failing = AgentHealth::Unavailable {
        reason: CODEX_RECOVERY_FAILING.into(),
    };
    let reaches = async |expected: bool| {
        tokio::time::timeout(Duration::from_secs(15), async {
            while (gateway.published_codex_health() == failing) != expected
                || gateway.codex_ready().await == expected
            {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .unwrap();
    };
    reaches(true).await;
    assert_eq!(
        gateway.codex_unavailable().await.reason,
        CODEX_RECOVERY_FAILING
    );
    std::fs::remove_file(recovery_path).unwrap();
    reaches(false).await;
    control.abort();
    app_server.abort();
}
