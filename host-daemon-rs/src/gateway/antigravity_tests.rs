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
        while gateway.antigravity_model_rows(&opted).is_empty() {
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
    })
    .await
    .expect("the Neon row never appeared");
    assert!(gateway.antigravity_model_rows(&legacy).is_empty());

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
    for (client, rx, renamed) in [
        (&legacy, &mut legacy_rx, false),
        (&opted, &mut opted_rx, true),
    ] {
        drain(rx);
        gateway
            .handle_antigravity_rpc(client, AntigravityMethod::Rename, &rename)
            .await
            .unwrap();
        let answer = next(rx, |frame| frame["id"] == 1).await;
        assert_eq!(answer.get("error").is_none(), renamed, "{answer}");
    }
    let named = next(&mut opted_rx, |frame| {
        frame["method"] == "thread/name/updated"
    })
    .await;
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
    assert!(!mentions_antigravity(&json!(marks)), "{}", json!(marks));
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
    assert!(gateway.antigravity_model_rows(&client).is_empty());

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
