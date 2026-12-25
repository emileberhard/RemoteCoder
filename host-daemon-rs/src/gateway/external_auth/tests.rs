use super::*;
use crate::notifications::history::NotificationOrigin;
use crate::providers::claude::settings::ClaudeSettings;
use crate::providers::codex::daemon::CodexAppServer;
use crate::providers::router::RouterConfig;
use crate::test_support::{FakeControl, TestGateway};
use axum::{Json, Router as HttpRouter, extract::State, routing::post};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use tokio::sync::Notify;

struct Backend {
    requests: AtomicUsize,
    hold: AtomicBool,
    wrong: AtomicBool,
    same: AtomicBool,
    initial: Value,
    entered: Notify,
    release: Notify,
    quota: std::sync::Mutex<Option<Value>>,
    quota_entered: tokio::sync::Semaphore,
    quota_release: tokio::sync::Semaphore,
}

async fn issue(State(backend): State<Arc<Backend>>) -> Json<Value> {
    Json(backend.initial.clone())
}

async fn renew(State(backend): State<Arc<Backend>>, Json(body): Json<Value>) -> Json<Value> {
    assert_eq!(body["account_id"], "workspace-a");
    assert_eq!(body["generation"].as_str().unwrap().len(), 64);
    backend.requests.fetch_add(1, Ordering::SeqCst);
    backend.entered.notify_one();
    if backend.hold.load(Ordering::SeqCst) {
        backend.release.notified().await;
    }
    if backend.same.load(Ordering::SeqCst) {
        return Json(backend.initial.clone());
    }
    Json(token(
        if backend.wrong.load(Ordering::SeqCst) {
            "workspace-b"
        } else {
            "workspace-a"
        },
        "renewed",
    ))
}

fn token(account: &str, label: &str) -> Value {
    let expiry = time::OffsetDateTime::now_utc() + time::Duration::hours(2);
    let claims = json!({"exp":expiry.unix_timestamp(),"label":label,
        "https://api.openai.com/auth":{"chatgpt_account_id":account}});
    let access = format!("e30.{}.fixture", URL_SAFE_NO_PAD.encode(claims.to_string()));
    json!({"access_token":access, "account_id":account, "plan_type":"pro",
        "expires_at":expiry.format(&time::format_description::well_known::Rfc3339).unwrap(),
        "generation":crate::ids::sha256_hex(access.as_bytes())})
}

fn copilot_fallback(state: &std::path::Path) -> Arc<crate::providers::external::ExternalProviders> {
    use crate::providers::external::{ExternalProvider, ExternalProviders};
    use crate::storage::private_state;
    let provider: ExternalProvider = serde_json::from_value(json!({
        "id": "copilot", "name": "Copilot", "baseUrl": "http://127.0.0.1:9/v1",
        "keyFile": "/private/copilot.key",
        "models": ["copilot/gemini-4-argon"],
    }))
    .unwrap();
    let catalogs = state.join("external-models");
    std::fs::create_dir_all(state).unwrap();
    private_state::ensure_private_directory(&catalogs).unwrap();
    private_state::write_json(
        &catalogs.join("copilot.json"),
        &json!({"models": [{"slug": "copilot/gemini-4-argon"}]}),
    )
    .unwrap();
    ExternalProviders::new(vec![provider], state)
        .unwrap()
        .unwrap()
}

struct Fixture {
    gateway: Arc<Gateway>,
    backend: Arc<Backend>,
    server: tokio::task::JoinHandle<()>,
    _directory: tempfile::TempDir,
    _host: TestGateway,
    claude: crate::providers::claude::settings::ClaudeTestSettings,
}

impl Drop for Fixture {
    fn drop(&mut self) {
        self.server.abort();
    }
}

impl Fixture {
    async fn serve_router(
        directory: &std::path::Path,
    ) -> (Arc<Backend>, tokio::task::JoinHandle<()>, RouterConfig) {
        use std::os::unix::fs::PermissionsExt;
        let key = directory.join("key");
        std::fs::write(&key, "fixture-key").unwrap();
        std::fs::set_permissions(&key, std::fs::Permissions::from_mode(0o600)).unwrap();
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let backend = Arc::new(Backend {
            requests: AtomicUsize::new(0),
            hold: AtomicBool::new(false),
            wrong: AtomicBool::new(false),
            same: AtomicBool::new(false),
            initial: token("workspace-a", "initial"),
            entered: Notify::new(),
            release: Notify::new(),
            quota: std::sync::Mutex::new(None),
            quota_entered: tokio::sync::Semaphore::new(0),
            quota_release: tokio::sync::Semaphore::new(0),
        });
        let app = HttpRouter::new()
            .route("/codex/token", post(issue))
            .route("/codex/renew", post(renew))
            .route(
                "/codex/quota",
                post(|State(backend): State<Arc<Backend>>| async move {
                    let value = backend.quota.lock().unwrap().clone();
                    match value {
                        Some(value) => {
                            backend.quota_entered.add_permits(1);
                            backend.quota_release.acquire().await.unwrap().forget();
                            (axum::http::StatusCode::OK, Json(value))
                        }
                        None => (
                            axum::http::StatusCode::NOT_FOUND,
                            Json(json!({"error":{"code":"account_not_found"}})),
                        ),
                    }
                }),
            )
            .with_state(Arc::clone(&backend));
        let server = tokio::spawn(async move {
            axum::serve(listener, app).await.unwrap();
        });
        (backend, server, RouterConfig::local_for_test(address, key))
    }

    async fn host_default() -> Self {
        Self::build(false).await
    }

    async fn with_fallback() -> Self {
        Self::build(true).await
    }

    async fn build(fallback: bool) -> Self {
        let directory = tempfile::tempdir().unwrap();
        let (backend, server, config) = Self::serve_router(directory.path()).await;
        let claude = ClaudeSettings::isolated_for_test();
        let journal = crate::observability::journal::Journal::disabled();
        let gateway = Gateway::with_notifier(
            Arc::new(CodexAppServer::new_for_test_socket(
                directory.path().join("c"),
            )),
            Arc::new(crate::push::PushService::new(
                crate::push::PushConfiguration::Disabled,
                journal.clone(),
                Arc::new(crate::devices::DeviceRegistry::temporary()),
                None,
            )),
            claude.settings.clone(),
            journal,
            crate::gateway::GatewayStorage::fixture(directory.path().join("state")),
            None,
            Some(super::ExternalAuth::new(
                crate::providers::codex::router::Router::for_test(config),
                "workspace-a".into(),
            )),
            fallback.then(|| copilot_fallback(&directory.path().join("state"))),
            None,
            None,
        );
        Self {
            gateway,
            backend,
            server,
            _directory: directory,
            _host: TestGateway::new(),
            claude,
        }
    }

    async fn authenticate(&self, control: &mut FakeControl) {
        let gateway = Arc::clone(&self.gateway);
        let generation = gateway.control.current().unwrap();
        let task = tokio::spawn(async move { gateway.authenticate_external(&generation).await });
        let request: Value = serde_json::from_str(
            &tokio::time::timeout(Duration::from_secs(30), control.requests.recv())
                .await
                .unwrap()
                .unwrap(),
        )
        .unwrap();
        assert_eq!(request["method"], "account/login/start");
        assert_eq!(request["params"]["type"], "chatgptAuthTokens");
        assert_eq!(request["params"]["chatgptAccountId"], "workspace-a");
        assert!(self.gateway.require_external_auth().await.is_err());
        self.gateway
            .handle_control_text(
                json!({"id":request["id"],"result":{"type":"chatgptAuthTokens"}}).to_string(),
                NotificationOrigin::Control { opened_after: 0 },
            )
            .await;
        task.await.unwrap().unwrap();
        self.gateway.require_external_auth().await.unwrap();
    }

    async fn callback(&self, id: i64) {
        self.gateway
            .handle_control_text(
                json!({"id":id,"method":REFRESH_METHOD,
            "params":{"reason":"unauthorized","previousAccountId":"workspace-a"}})
                .to_string(),
                NotificationOrigin::Control { opened_after: 0 },
            )
            .await;
    }
}

#[tokio::test]
async fn login_must_complete_before_admission_and_a_new_connection_must_log_in_again() {
    let fixture = Fixture::host_default().await;
    let mut control = FakeControl::attach(&fixture.gateway, 8).await;
    fixture.authenticate(&mut control).await;
    fixture.gateway.control.retire().await;
    assert!(fixture.gateway.require_external_auth().await.is_err());
    let mut replacement = FakeControl::attach(&fixture.gateway, 8).await;
    assert!(fixture.gateway.require_external_auth().await.is_err());
    fixture.authenticate(&mut replacement).await;
    fixture.gateway.control.retire().await;
}

#[tokio::test]
async fn concurrent_callbacks_share_one_rotation_and_the_broker_keeps_receiving() {
    let fixture = Fixture::host_default().await;
    let mut control = FakeControl::attach(&fixture.gateway, 8).await;
    fixture.authenticate(&mut control).await;
    fixture.backend.hold.store(true, Ordering::SeqCst);
    fixture.callback(41).await;
    fixture.backend.entered.notified().await;
    fixture.callback(42).await;
    fixture.backend.release.notify_one();
    let login: Value = serde_json::from_str(&control.requests.recv().await.unwrap()).unwrap();
    assert_eq!(login["method"], "account/login/start");
    fixture
        .gateway
        .handle_control_text(
            json!({"id":login["id"],"result":{"type":"chatgptAuthTokens"}}).to_string(),
            NotificationOrigin::Control { opened_after: 0 },
        )
        .await;
    let first: Value = serde_json::from_str(&control.requests.recv().await.unwrap()).unwrap();
    let second: Value = serde_json::from_str(&control.requests.recv().await.unwrap()).unwrap();
    assert_eq!(first["result"], second["result"]);
    assert_eq!(first["result"]["chatgptAccountId"], "workspace-a");
    assert_eq!(fixture.backend.requests.load(Ordering::SeqCst), 1);
    assert!(first.get("error").is_none());
    fixture.gateway.control.retire().await;
}

#[tokio::test]
async fn retiring_the_owner_cancels_renewal_without_publishing_to_the_replacement() {
    let fixture = Fixture::host_default().await;
    let mut control = FakeControl::attach(&fixture.gateway, 8).await;
    fixture.authenticate(&mut control).await;
    fixture.backend.hold.store(true, Ordering::SeqCst);
    fixture.callback(41).await;
    fixture.backend.entered.notified().await;
    fixture.gateway.control.retire().await;
    let mut replacement = FakeControl::attach(&fixture.gateway, 8).await;
    fixture.backend.release.notify_one();
    assert!(fixture.gateway.require_external_auth().await.is_err());
    fixture.authenticate(&mut replacement).await;
    assert!(replacement.requests.try_recv().is_err());
    fixture.gateway.control.retire().await;
}

#[tokio::test]
async fn a_slow_router_gets_a_failure_within_the_native_refresh_deadline() {
    let fixture = Fixture::host_default().await;
    let mut control = FakeControl::attach(&fixture.gateway, 8).await;
    fixture.authenticate(&mut control).await;
    fixture.backend.hold.store(true, Ordering::SeqCst);
    fixture.callback(41).await;
    fixture.backend.entered.notified().await;
    tokio::time::pause();
    let started = tokio::time::Instant::now();
    let response: Value = serde_json::from_str(&control.requests.recv().await.unwrap()).unwrap();
    assert!(started.elapsed() <= Duration::from_millis(7500));
    tokio::time::resume();
    assert_eq!(response["id"], 41);
    assert_eq!(response["error"]["code"], -32603);
    assert!(response.get("result").is_none());
    assert!(fixture.gateway.external_auth_error().is_some());
    fixture.backend.hold.store(false, Ordering::SeqCst);
    fixture.backend.release.notify_one();
    fixture.callback(42).await;
    let next: Value = serde_json::from_str(&control.requests.recv().await.unwrap()).unwrap();
    assert_eq!(next["method"], "account/login/start");
    fixture.gateway.control.retire().await;
}

#[tokio::test]
async fn an_unusable_renewal_fails_without_installing_or_returning_its_bearer() {
    for (wrong, expected) in [
        (true, "different account"),
        (false, "rejected token generation"),
    ] {
        let fixture = Fixture::host_default().await;
        let mut control = FakeControl::attach(&fixture.gateway, 8).await;
        fixture.authenticate(&mut control).await;
        fixture.backend.wrong.store(wrong, Ordering::SeqCst);
        fixture.backend.same.store(!wrong, Ordering::SeqCst);
        fixture.callback(41).await;
        let response: Value =
            serde_json::from_str(&control.requests.recv().await.unwrap()).unwrap();
        assert_eq!(response["id"], 41);
        assert_eq!(response["error"]["code"], -32603);
        let message = response["error"]["message"].as_str().unwrap();
        assert!(message.contains(expected), "{message}");
        assert!(response.get("result").is_none());
        let owner = fixture.gateway.control.current().unwrap();
        let installed = owner.auth.lock().unwrap().token.clone().unwrap();
        assert_eq!(installed.account_id, "workspace-a");
        assert!(fixture.gateway.external_auth_error().is_some());
        assert!(control.requests.try_recv().is_err());
        fixture.gateway.control.retire().await;
    }
}

#[tokio::test]
async fn only_an_expired_token_refuses_codex_work_before_native_dispatch() {
    let fixture = Fixture::host_default().await;
    let mut control = FakeControl::attach(&fixture.gateway, 8).await;
    fixture.authenticate(&mut control).await;
    fixture.server.abort();
    let refusal = async |method: &str, params: Value| {
        let request = json!({"id":1,"method":method,"params":params});
        fixture
            .gateway
            .account_request_error(method, request.as_object().unwrap())
            .await
    };
    let owner = fixture.gateway.control.current().unwrap();
    owner.auth.lock().unwrap().error = Some("router unavailable".into());
    for method in ["thread/resume", "turn/start"] {
        assert_eq!(refusal(method, json!({})).await, None);
    }
    owner
        .auth
        .lock()
        .unwrap()
        .token
        .as_mut()
        .unwrap()
        .expires_at = (time::OffsetDateTime::now_utc() - time::Duration::seconds(1))
        .format(&time::format_description::well_known::Rfc3339)
        .unwrap();
    for method in ["turn/start", "voice/session/start"] {
        assert!(
            refusal(method, json!({}))
                .await
                .unwrap()
                .contains("expired")
        );
    }
    let claude = json!({"threadId":"claude_0f5c2b8e-6d0e-4c43-9d54-2b1f0d6a7e11"});
    assert_eq!(refusal("turn/start", claude).await, None);
    assert!(control.requests.try_recv().is_err());
    fixture.gateway.control.retire().await;
    assert!(refusal("turn/start", json!({})).await.is_some());
}

#[tokio::test]
async fn consumer_auth_mutations_and_bearer_export_are_refused_before_native_dispatch() {
    let fixture = Fixture::host_default().await;
    for (method, params) in [
        ("account/login/start", json!({"type":"chatgptAuthTokens"})),
        ("account/logout", json!({})),
        ("getAuthStatus", json!({"includeToken":true})),
    ] {
        let object = json!({"id":1,"method":method,"params":params})
            .as_object()
            .unwrap()
            .clone();
        let error = fixture
            .gateway
            .account_request_error(method, &object)
            .await
            .unwrap();
        assert!(error.contains("llm-router"));
    }
    let object = json!({"id":1,"params":{"includeToken":false}})
        .as_object()
        .unwrap()
        .clone();
    assert!(
        fixture
            .gateway
            .account_request_error("getAuthStatus", &object)
            .await
            .is_none()
    );
}

#[tokio::test]
async fn native_partitions_ignore_refresh_without_answering() {
    let host = TestGateway::new();
    let mut control = FakeControl::attach(&host, 8).await;
    let message =
        json!({"id":41,"method":REFRESH_METHOD,"params":{"previousAccountId":"workspace-a"}});
    assert!(!host.handle_external_refresh(&message).await);
    host.handle_control_text(
        message.to_string(),
        NotificationOrigin::Control { opened_after: 0 },
    )
    .await;
    assert!(control.requests.try_recv().is_err());
    host.control.retire().await;
}

#[tokio::test]
async fn a_failed_host_quota_read_keeps_the_recent_usage_restored_from_disk() {
    use crate::accounts::types::{AccountSnapshot, AccountState, DEFAULT_CODEX, UsageWindow};
    let fixture = Fixture::host_default().await;
    let mut control = FakeControl::attach(&fixture.gateway, 8).await;
    fixture.authenticate(&mut control).await;
    let account =
        json!({"account":{"type":"chatgpt","email":"fixture@example.test","planType":"pro"}});
    let verified = crate::accounts::codex_identity_in_workspace(&account, "workspace-a");
    let observed = crate::time::unix_seconds() - 60.0;
    let home = tempfile::tempdir().unwrap();
    let paths = crate::config::HostPaths::from_home(home.path().to_path_buf()).unwrap();
    let seeded = AccountSnapshot {
        id: DEFAULT_CODEX.into(),
        provider: crate::providers::Provider::Codex,
        label: "Host default · ChatGPT".into(),
        enabled: true,
        generation: 1,
        is_default: true,
        identity: crate::accounts::codex_identity_in_workspace(&account, "workspace-a"),
        plan: Some("pro".into()),
        state: AccountState::Ready,
        windows: vec![UsageWindow {
            id: "codex:primary".into(),
            label: "Weekly".into(),
            duration_minutes: Some(10080),
            used_percent: 66.0,
            resets_at: None,
            model: None,
            observed_at: None,
        }],
        resets: crate::accounts::resets::from_router(Some(
            json!({"state":"known","available":5,"offers":null,"error":null}),
        )),
        observed_at: Some(observed),
        stale: false,
        error: None,
        active_turns: 0,
        incoming_call_routing_id: None,
    };
    let usage = paths.state("account-usage.json");
    std::fs::create_dir_all(usage.parent().unwrap()).unwrap();
    std::fs::write(
        &usage,
        serde_json::to_vec(&json!({ DEFAULT_CODEX: seeded })).unwrap(),
    )
    .unwrap();
    let accounts = crate::accounts::Accounts::open(
        &paths,
        Arc::clone(&fixture.gateway),
        fixture.claude.settings.clone(),
    )
    .await
    .unwrap();
    assert!(accounts.directory().await.accounts[0].resets.is_none());
    accounts.start_refresh().await;
    let request: Value = serde_json::from_str(
        &tokio::time::timeout(Duration::from_secs(30), control.requests.recv())
            .await
            .unwrap()
            .unwrap(),
    )
    .unwrap();
    assert_eq!(request["method"], "account/read");
    fixture
        .gateway
        .handle_control_text(
            json!({"id":request["id"],"result":account}).to_string(),
            NotificationOrigin::Control { opened_after: 0 },
        )
        .await;
    accounts.refresh_settled(Duration::from_secs(10)).await;
    let directory = accounts.directory().await;
    let row = directory
        .accounts
        .iter()
        .find(|row| row.id == DEFAULT_CODEX)
        .unwrap();
    assert_eq!(row.state, AccountState::Ready);
    assert!(row.stale);
    assert_eq!(row.identity, verified);
    assert_eq!(row.observed_at, Some(observed));
    assert_eq!(row.windows.len(), 1);
    assert_eq!(row.windows[0].used_percent, 66.0);
    fixture.gateway.control.retire().await;
}

#[tokio::test]
async fn an_auth_change_outside_the_gateway_reinstalls_router_tokens() {
    let fixture = Fixture::host_default().await;
    let mut control = FakeControl::attach(&fixture.gateway, 8).await;
    fixture.authenticate(&mut control).await;
    let notify = |mode: Value| {
        json!({"method":"account/updated","params":{"authMode":mode,"planType":"pro"}}).to_string()
    };
    fixture
        .gateway
        .handle_control_text(
            notify(json!("chatgptAuthTokens")),
            NotificationOrigin::Control { opened_after: 0 },
        )
        .await;
    assert!(fixture.gateway.external_auth_error().is_none());
    for mode in [Value::Null, json!("chatgpt")] {
        fixture
            .gateway
            .handle_control_text(
                notify(mode),
                NotificationOrigin::Control { opened_after: 0 },
            )
            .await;
        assert!(fixture.gateway.external_auth_error().is_some());
        let login: Value = serde_json::from_str(
            &tokio::time::timeout(Duration::from_secs(30), control.requests.recv())
                .await
                .unwrap()
                .unwrap(),
        )
        .unwrap();
        assert_eq!(login["method"], "account/login/start");
        assert_eq!(login["params"]["type"], "chatgptAuthTokens");
        assert_eq!(login["params"]["chatgptAccountId"], "workspace-a");
        fixture
            .gateway
            .handle_control_text(
                json!({"id":login["id"],"result":{"type":"chatgptAuthTokens"}}).to_string(),
                NotificationOrigin::Control { opened_after: 0 },
            )
            .await;
        tokio::time::timeout(Duration::from_secs(2), async {
            while fixture.gateway.external_auth_error().is_some() {
                tokio::task::yield_now().await;
            }
        })
        .await
        .unwrap();
    }
    fixture.gateway.control.retire().await;
}

#[tokio::test]
async fn reset_refresh_repeats_after_another_redemption_and_uses_normalized_router_resets() {
    use crate::accounts::types::{AccountState, DEFAULT_CODEX};
    let fixture = Fixture::host_default().await;
    let mut control = FakeControl::attach(&fixture.gateway, 8).await;
    fixture.authenticate(&mut control).await;
    let home = tempfile::tempdir().unwrap();
    let paths = crate::config::HostPaths::from_home(home.path().to_path_buf()).unwrap();
    let accounts = crate::accounts::Accounts::open(
        &paths,
        fixture.gateway.clone(),
        fixture.claude.settings.clone(),
    )
    .await
    .unwrap();
    let quota = |resets: Value| {
        json!({
            "account_id":"workspace-a",
            "observed_at":"2026-10-17T07:00:00Z",
            "rate_limits":{"accountId":"workspace-a","rateLimitResetCredits":{"availableCount":99,"credits":null},
                "rateLimits":{"primary":{"usedPercent":44,"windowDurationMins":10080}}},
            "resets":resets,
        })
    };
    *fixture.backend.quota.lock().unwrap() = Some(quota(
        json!({"state":"known","observed_at":"2026-10-17T07:00:00Z","available":2,"offers":null,"error":null}),
    ));
    accounts.refresh_reset_account(DEFAULT_CODEX.into());
    answer_reset_account(&fixture.gateway, &mut control).await;
    fixture
        .backend
        .quota_entered
        .acquire()
        .await
        .unwrap()
        .forget();
    accounts.refresh_reset_account(DEFAULT_CODEX.into());
    *fixture.backend.quota.lock().unwrap() = Some(quota(
        json!({"state":"known","observed_at":"2026-10-17T08:00:00Z","available":0,"offers":[],"error":null}),
    ));
    fixture.backend.quota_release.add_permits(1);
    answer_reset_account(&fixture.gateway, &mut control).await;
    fixture
        .backend
        .quota_entered
        .acquire()
        .await
        .unwrap()
        .forget();
    let pending = accounts.directory().await;
    assert!(pending.refreshing);
    assert!(pending.accounts[0].resets.is_none());
    assert!(pending.accounts[0].windows.is_empty());
    assert!(pending.accounts[0].stale);
    fixture.backend.quota_release.add_permits(1);
    accounts.refresh_settled(Duration::from_secs(30)).await;
    let settled = accounts.directory().await;
    assert!(!settled.refreshing);
    assert!(!settled.accounts[0].stale);
    assert_eq!(settled.accounts[0].state, AccountState::Ready);
    assert_eq!(settled.accounts[0].windows[0].used_percent, 44.0);
    let resets = serde_json::to_value(&settled.accounts[0].resets).unwrap();
    assert_eq!(
        resets,
        json!({"state":"known","observedAt":1792224000.0,"available":0,"offers":[],"error":null})
    );

    accounts.stop().await;
    fixture.gateway.control.retire().await;
}

async fn answer_reset_account(gateway: &Arc<Gateway>, control: &mut FakeControl) {
    let request: Value = serde_json::from_str(
        &tokio::time::timeout(Duration::from_secs(30), control.requests.recv())
            .await
            .unwrap()
            .unwrap(),
    )
    .unwrap();
    assert_eq!(request["method"], "account/read");
    gateway.handle_control_text(json!({"id":request["id"],"result":{"account":{"type":"chatgpt","email":"fixture@example.test","planType":"pro"}}}).to_string(), NotificationOrigin::Control { opened_after: 0 }).await;
}

#[tokio::test]
async fn interrupted_work_waits_a_bounded_time_for_sign_in_and_nothing_pending_starts_without_it() {
    use crate::gateway::provider_health::AgentHealth;
    use crate::runtime::recovery::{
        RecoveryJournal, RecoveryStore, RecoveryTask, RecoveryTaskStatus,
    };

    let fixture = Fixture::host_default().await;
    let _control = FakeControl::attach(&fixture.gateway, 8).await;
    fixture.server.abort();
    let generation = fixture.gateway.control.current().unwrap();
    fixture
        .gateway
        .sign_in_before_recovery(&generation)
        .await
        .unwrap();

    let interrupted = RecoveryTask {
        thread_id: "thr_interrupted".into(),
        turn_id: "turn-1".into(),
        parent_thread_id: None,
        depth: 0,
        recovery_attempts: 0,
        status: RecoveryTaskStatus::Suspended,
        error: None,
    };
    let journal = RecoveryJournal::new(
        "generation-1".into(),
        "0123456789abcdef0123456789abcdef".into(),
        vec![interrupted],
    )
    .unwrap();
    RecoveryStore::new(
        fixture
            ._directory
            .path()
            .join("state/codex-restart-recovery.json"),
    )
    .write(&journal)
    .unwrap();
    let gateway = Arc::clone(&fixture.gateway);
    let owner = Arc::clone(&generation);
    let waiting = tokio::spawn(async move { gateway.sign_in_before_recovery(&owner).await });
    let awaiting = AgentHealth::Unavailable {
        reason: "Codex is waiting for its subscription sign-in to resume interrupted work".into(),
    };
    tokio::time::timeout(Duration::from_secs(5), async {
        while fixture.gateway.published_codex_health() != awaiting {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    assert!(!waiting.is_finished());
    assert!(!fixture.gateway.codex_unavailable().await.retryable);

    tokio::time::pause();
    let started = tokio::time::Instant::now();
    tokio::time::timeout(Duration::from_secs(300), waiting)
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    assert!(started.elapsed() >= Duration::from_secs(110));
    assert_ne!(fixture.gateway.published_codex_health(), awaiting);
}

#[tokio::test]
async fn a_router_token_failure_leaves_codex_ready_and_starts_new_chats_on_the_fallback() {
    let fixture = Fixture::with_fallback().await;
    let _control = FakeControl::attach(&fixture.gateway, 8).await;
    fixture.server.abort();
    let generation = fixture.gateway.control.current().unwrap();
    assert!(
        fixture
            .gateway
            .authenticate_external(&generation)
            .await
            .is_err()
    );
    assert!(fixture.gateway.external_auth_error().is_some());

    *fixture.gateway.control_init_result.lock().await = Some(json!({}));
    fixture.gateway.refresh_provider_health().await;
    assert_eq!(
        fixture.gateway.published_codex_health(),
        crate::gateway::provider_health::AgentHealth::Fallback {
            reason: "Codex subscription sign-in failed".into(),
            fallback: "copilot".into(),
        }
    );

    let turn = json!({"id":1,"method":"turn/start","params":{"threadId":"thr_subscription"}})
        .as_object()
        .unwrap()
        .clone();
    assert!(
        fixture
            .gateway
            .account_request_error("turn/start", &turn)
            .await
            .is_none()
    );

    let mut start = json!({"model": "gpt-6.1-sol", "serviceTier": "fast",
        "collaborationMode": {"mode": "default", "settings": {"model": "gpt-6.1-sol"}}});
    fixture.gateway.start_on_fallback(&mut start).await.unwrap();
    assert_eq!(
        start,
        json!({"model": "copilot/gemini-4-argon", "modelProvider": "copilot",
            "collaborationMode": {"mode": "default", "settings": {"model": "copilot/gemini-4-argon"}}})
    );
}
