use std::time::Duration;

use serde_json::{Map, Value, json};
use tokio::sync::mpsc;

use super::ClientCommand;
use super::tests::test_client;
use crate::providers::antigravity::AntigravitySettings;
use crate::providers::antigravity::tests::fake_agent;
use crate::rpc::dispatch::{AntigravityMethod, OwnedRoute, OwnedTarget};

fn object(params: Value) -> Map<String, Value> {
    let Value::Object(object) = json!({"id": 1, "params": params}) else {
        unreachable!()
    };
    object
}

fn drain(rx: &mut mpsc::Receiver<ClientCommand>) -> Vec<Value> {
    let mut frames = Vec::new();
    while let Ok(command) = rx.try_recv() {
        if let ClientCommand::Text(raw) = command {
            frames.push(serde_json::from_str(&raw).unwrap());
        }
    }
    frames
}

async fn next(rx: &mut mpsc::Receiver<ClientCommand>, wanted: impl Fn(&Value) -> bool) -> Value {
    loop {
        let command = tokio::time::timeout(Duration::from_secs(20), rx.recv())
            .await
            .expect("the expected frame did not arrive")
            .expect("client channel closed");
        if let ClientCommand::Text(raw) = command {
            let frame: Value = serde_json::from_str(&raw).unwrap();
            if wanted(&frame) {
                return frame;
            }
        }
    }
}

fn mentions_antigravity(value: &Value) -> bool {
    value.to_string().contains("antigravity")
}

#[tokio::test]
async fn only_clients_that_opt_in_see_or_reach_antigravity() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path().canonicalize().unwrap();
    let gateway = crate::test_support::TestGateway::new();
    gateway
        .install_antigravity(AntigravitySettings::for_test(
            &fake_agent(&root, "normal"),
            &root,
        ))
        .await
        .unwrap();
    let (legacy_tx, mut legacy_rx) = mpsc::channel(1024);
    let (opted_tx, mut opted_rx) = mpsc::channel(1024);
    let legacy = test_client(1, legacy_tx);
    let mut opted = test_client(2, opted_tx);
    opted.antigravity = true;
    gateway.clients.insert(1, legacy.clone());
    gateway.clients.insert(2, opted.clone());

    tokio::time::timeout(Duration::from_secs(60), async {
        while gateway.antigravity_model_rows(&opted).await.is_empty() {
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
    })
    .await
    .expect("the Neon row never appeared");
    assert!(gateway.antigravity_model_rows(&legacy).await.is_empty());

    gateway
        .handle_antigravity_rpc(&legacy, AntigravityMethod::ThreadList, &object(json!({})))
        .await
        .unwrap();
    let refused = next(&mut legacy_rx, |frame| frame["id"] == 1).await;
    assert!(refused.get("error").is_some(), "{refused}");

    gateway
        .handle_antigravity_rpc(
            &opted,
            AntigravityMethod::ThreadStart,
            &object(json!({"model": "antigravity/gemini-4-neon", "cwd": root})),
        )
        .await
        .unwrap();
    let started = next(&mut opted_rx, |frame| frame["id"] == 1).await;
    let thread = started["result"]["thread"]["id"]
        .as_str()
        .unwrap()
        .to_owned();
    gateway
        .handle_antigravity_rpc(
            &opted,
            AntigravityMethod::TurnStart,
            &object(json!({
                "threadId": thread,
                "clientUserMessageId": "client-1",
                "input": [{"type": "text", "text": "slow", "text_elements": []}],
            })),
        )
        .await
        .unwrap();
    let turn = next(&mut opted_rx, |frame| frame["id"] == 1).await["result"]["turn"]["id"]
        .as_str()
        .unwrap()
        .to_owned();
    next(&mut opted_rx, |frame| {
        frame["method"] == "item/agentMessage/delta"
    })
    .await;

    for (client, rx, sees) in [
        (&legacy, &mut legacy_rx, false),
        (&opted, &mut opted_rx, true),
    ] {
        drain(rx);
        gateway
            .handle_daemon_active_turns(client, Some(json!(9)))
            .await
            .unwrap();
        let active = next(rx, |frame| frame["id"] == 9).await;
        assert_eq!(mentions_antigravity(&active["result"]["activeTurns"]), sees);
    }

    gateway
        .handle_antigravity_rpc(
            &opted,
            AntigravityMethod::TurnInterrupt,
            &object(json!({"threadId": thread, "turnId": turn})),
        )
        .await
        .unwrap();
    next(&mut opted_rx, |frame| frame["method"] == "turn/completed").await;
    let leaked: Vec<Value> = drain(&mut legacy_rx)
        .into_iter()
        .filter(mentions_antigravity)
        .collect();
    assert!(leaked.is_empty(), "{leaked:?}");

    for (client, rx, sees) in [
        (&legacy, &mut legacy_rx, false),
        (&opted, &mut opted_rx, true),
    ] {
        drain(rx);
        gateway
            .handle_owned_rpc(
                client.id,
                client,
                "daemon/replayNotifications",
                OwnedTarget::Gateway(OwnedRoute::ReplayNotifications),
                &object(json!({"sinceUnixSeconds": 0})),
            )
            .await
            .unwrap();
        let replay = next(rx, |frame| frame["id"] == 1).await;
        assert!(replay.get("error").is_none(), "{replay}");
        assert_eq!(mentions_antigravity(&replay["result"]), sees);
    }

    let rename = object(json!({"threadId": thread, "name": "Mine"}));
    drain(&mut legacy_rx);
    gateway
        .handle_antigravity_rpc(&legacy, AntigravityMethod::Rename, &rename)
        .await
        .unwrap();
    let answer = next(&mut legacy_rx, |frame| frame["id"] == 1).await;
    assert!(answer.get("error").is_some(), "{answer}");

    drain(&mut opted_rx);
    gateway
        .handle_antigravity_rpc(&opted, AntigravityMethod::Rename, &rename)
        .await
        .unwrap();
    let relevant = |frame: &Value| frame["id"] == 1 || frame["method"] == "thread/name/updated";
    let first = next(&mut opted_rx, relevant).await;
    let second = next(&mut opted_rx, relevant).await;
    let (answer, named) = if first["id"] == 1 {
        (first, second)
    } else {
        (second, first)
    };
    assert_eq!(answer["id"], 1);
    assert!(answer.get("error").is_none(), "{answer}");
    assert_eq!(named["method"], "thread/name/updated");
    assert_eq!(named["params"]["threadId"], thread.as_str());
    assert_eq!(named["params"]["threadName"], "Mine");
    let leaked: Vec<Value> = drain(&mut legacy_rx)
        .into_iter()
        .filter(mentions_antigravity)
        .collect();
    assert!(leaked.is_empty(), "{leaked:?}");
    let marks = gateway
        .marks
        .read(crate::time::unix_seconds() as i64)
        .await
        .unwrap();
    assert!(marks.threads[&thread].manual_name);
    gateway
        .handle_antigravity_rpc(
            &opted,
            AntigravityMethod::ThreadRead,
            &object(json!({"threadId": thread})),
        )
        .await
        .unwrap();
    let read = next(&mut opted_rx, |frame| frame["id"] == 1).await;
    assert_eq!(read["result"]["thread"]["name"], "Mine");
}

#[tokio::test]
async fn a_failed_antigravity_setup_keeps_the_gateway_and_reports_why() {
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path().canonicalize().unwrap();
    let legacy = root.join("gemini/antigravity-cli/conversations");
    std::fs::create_dir_all(&legacy).unwrap();
    let destination = root.join(".gemini/antigravity-cli");
    std::fs::create_dir_all(&destination).unwrap();
    std::fs::write(destination.join("conversations"), "blocks migration").unwrap();
    let gateway = crate::test_support::TestGateway::new();
    gateway
        .install_antigravity(AntigravitySettings::for_test(
            &fake_agent(&root, "normal"),
            &root,
        ))
        .await
        .unwrap();
    let (tx, mut rx) = mpsc::channel(64);
    let mut client = test_client(1, tx);
    client.antigravity = true;
    assert!(gateway.antigravity().is_none());
    assert!(gateway.antigravity_model_rows(&client).await.is_empty());

    gateway
        .handle_antigravity_rpc(&client, AntigravityMethod::Status, &object(json!({})))
        .await
        .unwrap();
    let status = next(&mut rx, |frame| frame["id"] == 1).await["result"].clone();
    assert_eq!(status["enabled"], true);
    assert_eq!(status["status"], "unavailable");
    assert!(status["modelAvailable"].is_null());
    assert!(
        status["error"]
            .as_str()
            .unwrap()
            .contains("migrating Antigravity")
    );

    gateway
        .handle_antigravity_rpc(&client, AntigravityMethod::ThreadList, &object(json!({})))
        .await
        .unwrap();
    let listed = next(&mut rx, |frame| frame["id"] == 1).await;
    assert!(listed.get("error").is_some(), "{listed}");
}

#[tokio::test]
async fn router_launch_uses_exact_turn_identity_and_projects_legacy_clients() {
    use crate::providers::router::{Router as InferenceRouter, RouterConfig};
    use axum::{
        Json, Router,
        extract::{Path, Query, State},
        routing::{get, post},
    };
    use std::{collections::HashMap, os::unix::fs::PermissionsExt, sync::Arc};

    type Calls = Arc<std::sync::Mutex<Vec<(String, Value)>>>;
    async fn prompt(
        State(calls): State<Calls>,
        Path(route): Path<String>,
        Json(payload): Json<Value>,
    ) -> Json<Value> {
        calls.lock().unwrap().push((route, payload));
        Json(json!({}))
    }
    async fn outcome(Query(query): Query<HashMap<String, String>>) -> Json<Value> {
        assert!(query["thread"].starts_with("antigravity_"));
        assert!(!query["turn"].is_empty());
        assert_eq!(query["model"], "gemini-router-fixture");
        Json(json!({
            "provider": "vertex",
            "error": {"status": 429, "message": "Fixture quota exhausted", "resets_at": "2099-12-01T00:00:00Z"},
        }))
    }

    let prompt_receipt = |thread: &str, turn: &str, effort: Value| {
        json!({
            "headers": {"X-Llm-Router-Thread": thread, "X-Llm-Router-Turn": turn},
            "model": "gemini-router-fixture",
            "effort": effort,
        })
    };

    let calls = Calls::default();
    let router = Router::new()
        .route("/accounts/thread-routes", get(|| async { Json(json!({
            "routes": {},
            "claude": ["subscription"],
            "codex": ["subscription"],
            "route_options": {"gemini": [
                {"id": "vertex", "name": "Fixture Vertex"},
                {"id": "copilot", "name": "Fixture Copilot"},
            ]},
        })) }))
        .route("/via/:route/v1beta/models", get(|Path(route): Path<String>| async move {
            let models: &[&str] = if route == "copilot" { &["gemini-4-neon"] } else { &["gemini-router-fixture", "gemini-custom-fixture"] };
            Json(json!({"models": models.iter().map(|model| json!({
                "name": format!("models/{model}"), "baseModelId": model, "displayName": "Router Fixture",
                "inputTokenLimit": 60000, "outputTokenLimit": 4000, "thinking": true,
                "supportedGenerationMethods": ["generateContent", "streamGenerateContent", "countTokens"],
            })).collect::<Vec<_>>()}))
        }))
        .route("/via/:route/fixture/prompt", post(prompt))
        .route("/accounts/gemini-turns", get(outcome))
        .with_state(calls.clone());
    let (address, server) = crate::test_support::serve(router).await;
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path().canonicalize().unwrap();
    let key = root.join("key");
    std::fs::write(&key, "fixture-only-router-key").unwrap();
    std::fs::set_permissions(&key, std::fs::Permissions::from_mode(0o600)).unwrap();
    std::fs::create_dir_all(root.join(".gemini/config")).unwrap();
    std::fs::write(
        root.join(".gemini/config/remotecoder.json"),
        r#"{"autoCompactTokens": 400000}"#,
    )
    .unwrap();

    let gateway = crate::test_support::TestGateway::new();
    gateway.set_inference_router(Arc::new(
        InferenceRouter::new(Some(RouterConfig::local_for_test(address, key))).unwrap(),
    ));
    gateway
        .install_antigravity(AntigravitySettings::for_test(
            &fake_agent(&root, "routed_exhausted"),
            &root,
        ))
        .await
        .unwrap();

    let (old_tx, mut old_rx) = mpsc::channel(256);
    let mut old = test_client(1, old_tx);
    old.antigravity = true;
    gateway.clients.insert(old.id, old.clone());
    let (new_tx, mut new_rx) = mpsc::channel(256);
    let mut client = test_client(2, new_tx);
    client.antigravity = true;
    client.antigravity_routes = true;
    gateway.clients.insert(client.id, client.clone());

    let provider = gateway.antigravity().unwrap();
    tokio::time::timeout(Duration::from_secs(10), async {
        while provider.health()["quota"]["revision"] == 0 {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    let mut options = json!({"routes": {}, "route_options": {"gemini": [{"id":"vertex","name":"Fixture Vertex","budget":{"limit_usd":150,"used_usd":null,"resets_at":"2099-12-01T00:00:00Z","editable":true}}]}});
    provider.add_thread_routes(&mut options);
    assert_eq!(options["route_options"]["gemini"][0]["id"], "auto");
    let subscription = &options["route_options"]["gemini"][1];
    assert_eq!(subscription["id"], "subscription");
    assert!(subscription["quota"].is_array());
    assert!(subscription.get("credits").is_none());
    assert!(options["route_options"]["gemini"][2]["budget"]["used_usd"].is_null());
    let rows = gateway.antigravity_model_rows(&client).await;
    assert!(
        rows.iter()
            .any(|row| row["model"] == "antigravity/gemini-3.8-flash")
    );
    assert!(
        rows.iter()
            .any(|row| row["model"] == "antigravity/gemini-router-fixture")
    );
    assert!(
        rows.iter()
            .any(|row| row["model"] == "antigravity/gemini-4-neon" && row["isDefault"] == true)
    );
    let old_rows = gateway.antigravity_model_rows(&old).await;
    assert_eq!(old_rows.len(), 1);
    assert_eq!(old_rows[0]["model"], "antigravity/gemini-4-neon");
    assert_eq!(old_rows[0]["defaultReasoningEffort"], "high");

    let default = provider.start_thread(&json!({"cwd": root})).await.unwrap();
    assert_eq!(default["model"], "antigravity/gemini-4-neon");
    let response = provider
        .start_thread(&json!({"model": "antigravity/gemini-router-fixture", "cwd": root}))
        .await
        .unwrap();
    let thread = response["thread"]["id"].as_str().unwrap();
    gateway
        .handle_antigravity_rpc(
            &client,
            AntigravityMethod::UpdateSettings,
            &object(json!({"threadId": thread, "route": "copilot"})),
        )
        .await
        .unwrap();
    let stored = next(&mut new_rx, |frame| frame["id"] == 1).await;
    assert_eq!(stored["result"]["route"], "copilot", "{stored}");
    let mut choices = json!({"routes": {}});
    provider.add_thread_routes(&mut choices);
    assert_eq!(choices["routes"][thread], "copilot");
    gateway
        .handle_antigravity_rpc(
            &client,
            AntigravityMethod::TurnStart,
            &object(json!({"threadId": thread, "input": [{"type":"text","text":"hello"}]})),
        )
        .await
        .unwrap();
    let failed = next(&mut new_rx, |frame| frame["method"] == "turn/completed").await;
    assert!(
        failed["params"]["turn"]["error"]["message"]
            .as_str()
            .unwrap()
            .contains("unavailable on inference route copilot")
    );
    assert!(calls.lock().unwrap().is_empty());

    gateway
        .handle_antigravity_rpc(
            &client,
            AntigravityMethod::UpdateSettings,
            &object(json!({"threadId": thread, "route": null})),
        )
        .await
        .unwrap();
    let reset = next(&mut new_rx, |frame| {
        frame["id"] == 1 && frame["result"].get("route").is_some()
    })
    .await;
    assert!(reset["result"]["route"].is_null());
    gateway
        .handle_antigravity_rpc(
            &client,
            AntigravityMethod::TurnStart,
            &object(json!({"threadId": thread, "input": [{"type":"text","text":"held"}]})),
        )
        .await
        .unwrap();
    let start = next(&mut new_rx, |frame| frame["method"] == "turn/started").await;
    assert_eq!(start["params"]["turn"]["rcInferenceRoute"]["id"], "auto");
    gateway
        .handle_antigravity_rpc(
            &client,
            AntigravityMethod::UpdateSettings,
            &object(json!({"threadId": thread, "route": "vertex"})),
        )
        .await
        .unwrap();
    let busy = next(&mut new_rx, |frame| frame["error"].is_object()).await;
    assert_eq!(busy["error"]["data"]["kind"], "conversation_busy");
    std::fs::write(root.join("release"), "").unwrap();
    let completion = next(&mut new_rx, |frame| frame["method"] == "turn/completed").await;
    let turn = &completion["params"]["turn"];
    assert_eq!(turn["status"], "failed");
    assert_eq!(turn["error"]["message"], "Fixture quota exhausted");
    assert_eq!(
        turn["rcInferenceRoute"],
        json!({"id":"vertex","name":"Fixture Vertex"})
    );
    assert_eq!(
        *calls.lock().unwrap(),
        vec![(
            "auto".to_owned(),
            prompt_receipt(thread, turn["id"].as_str().unwrap(), Value::Null)
        )],
    );
    let installed: Value =
        serde_json::from_slice(&std::fs::read(root.join(".gemini/config/config.json")).unwrap())
            .unwrap();
    assert!(
        installed["models"]["list"]
            .as_array()
            .unwrap()
            .iter()
            .all(|entry| entry["modelId"]
                .as_str()
                .unwrap()
                .starts_with("gemini-router-fixture")),
        "{installed}"
    );
    let resumed = provider
        .resume_thread(&json!({"threadId": thread}))
        .await
        .unwrap();
    assert_eq!(resumed["reasoningEffort"], Value::Null);

    let older = next(&mut old_rx, |frame| {
        frame["method"] == "turn/completed" && frame["params"]["turn"]["id"] == turn["id"]
    })
    .await;
    assert_eq!(older["params"]["turn"]["status"], "failed");
    assert!(older["params"]["turn"].get("rcInferenceRoute").is_none());
    gateway
        .handle_antigravity_rpc(
            &client,
            AntigravityMethod::ThreadRead,
            &object(json!({"threadId": thread, "includeTurns": true})),
        )
        .await
        .unwrap();
    let read = next(&mut new_rx, |frame| frame["result"].get("thread").is_some()).await;
    assert_eq!(
        read["result"]["thread"]["turns"][1]["rcInferenceRoute"],
        turn["rcInferenceRoute"]
    );
    assert!(read["result"]["thread"]["reasoningEffort"].is_null());
    gateway
        .handle_antigravity_rpc(
            &old,
            AntigravityMethod::ThreadRead,
            &object(json!({"threadId": thread, "includeTurns": true})),
        )
        .await
        .unwrap();
    let read = next(&mut old_rx, |frame| frame["result"].get("thread").is_some()).await;
    assert!(
        read["result"]["thread"]["turns"][1]
            .get("rcInferenceRoute")
            .is_none()
    );
    assert_eq!(read["result"]["thread"]["reasoningEffort"], "high");
    let job =
        crate::providers::antigravity::Antigravity::job_thread_id("agent-antigravity-route-test");
    assert!(
        provider
            .open_job_thread(&job, &root, None, "gemini-router-fixture", None, None)
            .await
            .is_ok()
    );
    let job_turn = provider
        .dispatch_job(
            &job,
            "job-input",
            "hello",
            ("gemini-router-fixture", None),
            crate::providers::antigravity::SessionContext::default(),
            root.join("fixture.sock"),
        )
        .await
        .unwrap_or_else(|_| panic!("routeless job failed to start"));
    let started = next(&mut new_rx, |frame| {
        frame["method"] == "turn/started" && frame["params"]["turn"]["id"] == job_turn
    })
    .await;
    assert_eq!(started["params"]["turn"]["rcInferenceRoute"]["id"], "auto");
    next(&mut new_rx, |frame| {
        frame["method"] == "turn/completed" && frame["params"]["turn"]["id"] == job_turn
    })
    .await;
    assert_eq!(
        calls.lock().unwrap().last().unwrap(),
        &(
            "auto".to_owned(),
            prompt_receipt(&job, &job_turn, Value::Null)
        )
    );
    assert!(
        provider
            .validate_job("hello", "gemini-4-neon", None, Some("auto"))
            .await
            .is_ok()
    );
    let pinned =
        crate::providers::antigravity::Antigravity::job_thread_id("agent-antigravity-vertex-test");
    assert!(
        provider
            .open_job_thread(
                &pinned,
                &root,
                None,
                "gemini-router-fixture",
                None,
                Some("vertex")
            )
            .await
            .is_ok()
    );
    let mut choices = json!({"routes": {}});
    provider.add_thread_routes(&mut choices);
    assert_eq!(choices["routes"][&pinned], "vertex");
    let pinned_turn = provider
        .dispatch_job(
            &pinned,
            "pinned-input",
            "hello",
            ("gemini-router-fixture", None),
            crate::providers::antigravity::SessionContext::default(),
            root.join("fixture.sock"),
        )
        .await
        .unwrap_or_else(|_| panic!("vertex job failed to start"));
    let started = next(&mut new_rx, |frame| {
        frame["method"] == "turn/started" && frame["params"]["turn"]["id"] == pinned_turn
    })
    .await;
    assert_eq!(
        started["params"]["turn"]["rcInferenceRoute"]["id"],
        "vertex"
    );
    next(&mut new_rx, |frame| {
        frame["method"] == "turn/completed" && frame["params"]["turn"]["id"] == pinned_turn
    })
    .await;
    assert_eq!(
        calls.lock().unwrap().last().unwrap(),
        &(
            "vertex".to_owned(),
            prompt_receipt(&pinned, &pinned_turn, Value::Null)
        )
    );

    provider.set_default_route("vertex".into()).await.unwrap();
    let mut choices = json!({"routes": {}});
    provider.add_thread_routes(&mut choices);
    assert_eq!(choices["gemini_route"], "vertex");
    gateway
        .handle_antigravity_rpc(
            &client,
            AntigravityMethod::TurnStart,
            &object(json!({
                "threadId": thread, "effort": "high", "input": [{"type":"text","text":"default"}],
            })),
        )
        .await
        .unwrap();
    let defaulted = next(&mut new_rx, |frame| {
        frame["method"] == "turn/completed"
            && frame["params"]["turn"]["id"] != turn["id"]
            && frame["params"]["turn"]["id"] != job_turn
            && frame["params"]["turn"]["id"] != pinned_turn
    })
    .await;
    assert_eq!(
        defaulted["params"]["turn"]["rcInferenceRoute"]["id"],
        "vertex"
    );
    assert_eq!(
        calls.lock().unwrap().last().unwrap(),
        &(
            "vertex".to_owned(),
            prompt_receipt(
                thread,
                defaulted["params"]["turn"]["id"].as_str().unwrap(),
                json!("high"),
            )
        )
    );
    let resumed = provider
        .resume_thread(&json!({"threadId": thread}))
        .await
        .unwrap();
    assert_eq!(resumed["reasoningEffort"], "high");
    provider.shutdown().await;
    server.abort();
}
