#![cfg(target_os = "macos")]

use std::path::Path;
use std::process::{Command, Stdio};
use std::time::Duration;

use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, UnixListener};
use tokio_tungstenite::tungstenite::Message;

fn configuration(root: &Path, port: u16) {
    std::fs::write(root.join("gateway.env"), format!("RC_CODEX_GATEWAY_BIND_HOST=127.0.0.1\nRC_CODEX_GATEWAY_PORT={port}\nRC_CODEX_GATEWAY_AUTH_TOKEN=isolated-agent-client-token-0123456789\n")).unwrap();
}

async fn initialize(socket: &mut tokio_tungstenite::WebSocketStream<tokio::net::TcpStream>) {
    socket
        .send(Message::Text(json!({"method":"daemon/ready"}).to_string()))
        .await
        .unwrap();
    let Message::Text(text) = socket.next().await.unwrap().unwrap() else {
        panic!("No initialize request");
    };
    assert_eq!(
        serde_json::from_str::<Value>(&text).unwrap()["method"],
        "initialize"
    );
    socket
        .send(Message::Text(json!({"id":0,"result":{}}).to_string()))
        .await
        .unwrap();
    let Message::Text(text) = socket.next().await.unwrap().unwrap() else {
        panic!("No initialized notification");
    };
    assert_eq!(
        serde_json::from_str::<Value>(&text).unwrap()["method"],
        "initialized"
    );
}

async fn respond(listener: &TcpListener, answer: impl FnOnce(&Value) -> Value) {
    let (stream, _) = listener.accept().await.unwrap();
    let mut socket = tokio_tungstenite::accept_async(stream).await.unwrap();
    initialize(&mut socket).await;
    let Message::Text(text) = socket.next().await.unwrap().unwrap() else {
        panic!("No operation request");
    };
    let request: Value = serde_json::from_str(&text).unwrap();
    let mut response = answer(&request);
    response["id"] = request["id"].clone();
    socket
        .send(Message::Text(response.to_string()))
        .await
        .unwrap();
}

fn agent(root: &Path) -> tokio::process::Command {
    let mut command =
        tokio::process::Command::new(env!("CARGO_BIN_EXE_remote-coder-codex-gateway"));
    command
        .env_clear()
        .env("HOME", root)
        .arg("--env-file")
        .arg(root.join("gateway.env"))
        .arg("agent");
    command
}

#[tokio::test]
async fn agent_client_stale_scoped_socket_never_falls_back_to_bearer() {
    let root = tempfile::tempdir().unwrap();
    let gateway = TcpListener::bind("127.0.0.1:0").await.unwrap();
    configuration(root.path(), gateway.local_addr().unwrap().port());
    let path = root.path().join("other-job.sock");
    let scoped = UnixListener::bind(&path).unwrap();
    let server = tokio::spawn(async move {
        let (mut stream, _) = scoped.accept().await.unwrap();
        let mut line = String::new();
        BufReader::new(&mut stream)
            .read_line(&mut line)
            .await
            .unwrap();
        let request: Value = serde_json::from_str(&line).unwrap();
        assert_eq!(request["method"], "messageParent");
        assert_eq!(request["params"]["deliveryId"], "stable-detached-message");
        stream.write_all(b"{\"error\":{\"kind\":\"unprovenCaller\",\"message\":\"Peer does not belong to this job\",\"retryable\":false}}\n").await.unwrap();
    });
    let output = agent(root.path())
        .env("RC_AGENT_JOB_SOCKET", &path)
        .args([
            "message",
            "parent",
            "Detached callback",
            "--delivery-id",
            "stable-detached-message",
            "--json",
        ])
        .output()
        .await
        .unwrap();
    assert_eq!(output.status.code(), Some(4), "{output:?}");
    assert!(output.stdout.is_empty());
    let diagnostic: Value = serde_json::from_slice(&output.stderr).unwrap();
    assert_eq!(diagnostic["error"]["kind"], "unprovenCaller");
    assert_eq!(diagnostic["request_id"], "stable-detached-message");
    assert_eq!(
        gateway.into_std().unwrap().accept().unwrap_err().kind(),
        std::io::ErrorKind::WouldBlock
    );
    server.await.unwrap();
}

#[tokio::test]
async fn agent_client_explicit_context_uses_authenticated_owner_despite_stale_socket() {
    let root = tempfile::tempdir().unwrap();
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    configuration(root.path(), listener.local_addr().unwrap().port());
    let path = root.path().join("other-job.sock");
    let stale = UnixListener::bind(&path).unwrap();
    let server = tokio::spawn(async move {
        respond(&listener, |request| {
            assert_eq!(request["method"], "agent/jobs/message");
            assert_eq!(
                request["params"]["caller"],
                json!({"kind":"captured","contextId":"explicit-captured-origin"})
            );
            assert_eq!(request["params"]["deliveryId"], "stable-detached-message");
            json!({"result":{"deliveryId":"stable-detached-message","deliveryState":{"kind":"accepted","receipt":"fixture-native-custody"}}})
        })
        .await;
    });
    let output = agent(root.path())
        .env("RC_AGENT_JOB_SOCKET", &path)
        .args([
            "message",
            "parent",
            "Detached callback",
            "--caller-context",
            "explicit-captured-origin",
            "--delivery-id",
            "stable-detached-message",
            "--json",
        ])
        .output()
        .await
        .unwrap();
    assert!(output.status.success(), "{output:?}");
    assert!(output.stderr.is_empty());
    let receipt: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(receipt["deliveryId"], "stable-detached-message");
    assert_eq!(receipt["deliveryState"]["kind"], "accepted");
    assert_eq!(
        stale.into_std().unwrap().accept().unwrap_err().kind(),
        std::io::ErrorKind::WouldBlock
    );
    server.await.unwrap();
}

#[test]
fn agent_client_format_only_reserves_stdout_for_envelopes() {
    use std::io::Write;
    let format = |text: &str, input: &str, identity: &[&str]| {
        let mut child = Command::new(env!("CARGO_BIN_EXE_remote-coder-codex-gateway"))
            .env_clear()
            .args(["agent", "message", "parent", text, "--format-only"])
            .args(identity)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        let mut stdin = child.stdin.take().unwrap();
        stdin.write_all(input.as_bytes()).unwrap();
        drop(stdin);
        child.wait_with_output().unwrap()
    };
    let identity = [
        "--sender-id",
        "/root/fixture",
        "--reply-tool",
        "collaboration.send_message",
        "--reply-target",
        "/root/fixture",
        "--delivery-id",
        "format-fixture",
    ];
    for (text, input, identity) in [
        ("", "", &[][..]),
        ("Fixture message", "", &[][..]),
        ("-", " \n\t", &identity[..]),
    ] {
        let output = format(text, input, identity);
        assert_eq!(output.status.code(), Some(2));
        assert!(output.stdout.is_empty());
        let diagnostic: Value = serde_json::from_slice(&output.stderr).unwrap();
        assert_eq!(diagnostic["ok"], false);
        assert_eq!(diagnostic["error"]["kind"], "usage");
    }
    let input = "A multiline\nmessage from stdin";
    let output = format("-", input, &identity);
    assert!(output.status.success(), "{output:?}");
    assert!(output.stderr.is_empty());
    let envelope = String::from_utf8(output.stdout).unwrap();
    assert!(envelope.starts_with("<agent_message"));
    assert!(envelope.contains(input));
    assert!(envelope.trim_end().ends_with("</agent_message>"));
}

#[tokio::test]
async fn agent_client_listing_preserves_cluster_coverage_and_cursor() {
    let root = tempfile::tempdir().unwrap();
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    configuration(root.path(), listener.local_addr().unwrap().port());
    let server = tokio::spawn(async move {
        for local in [false, true] {
            respond(&listener, |request| {
                assert_eq!(request["method"], "agent/cluster/list");
                assert_eq!(request["params"]["local"], local);
                assert_eq!(request["params"]["active"], true);
                assert_eq!(request["params"]["cursor"], "previous");
                json!({"result":{"agents":[],"coverage":[{"hostId":"peer","state":"unreachable"}],"nextCursor":"next","warnings":[]}})
            })
            .await;
        }
    });
    for local in [false, true] {
        let mut command = agent(root.path());
        command.args(["list", "--active", "--cursor", "previous", "--json"]);
        if local {
            command.arg("--local");
        }
        let output = command.output().await.unwrap();
        assert!(output.status.success(), "{output:?}");
        let page: Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(page["coverage"][0]["state"], "unreachable");
        assert_eq!(page["nextCursor"], "next");
    }
    server.await.unwrap();
}

fn formatting_context() -> Value {
    json!({
        "context":{"contextId":"proven-context","provider":"codex","threadId":"proven-thread","turnId":"proven-turn"},
        "conversation":{"provider":"codex","providerHome":{"kind":"known","path":"/fixture/codex"},"threadId":"proven-thread"},
        "senderId":"agent-codex-1700000000000000000-aabbccdd",
        "jobId":"agent-codex-1700000000000000000-aabbccdd"
    })
}

#[tokio::test]
async fn agent_client_format_only_uses_gateway_proof_and_owning_host() {
    for explicit_context in [false, true] {
        let host = if explicit_context {
            "owning-gateway-host".to_owned()
        } else {
            nix::unistd::gethostname()
                .unwrap()
                .to_str()
                .unwrap()
                .split('.')
                .next()
                .unwrap()
                .to_ascii_lowercase()
        };
        let expected_host = host.clone();
        let root = tempfile::tempdir().unwrap();
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        configuration(root.path(), listener.local_addr().unwrap().port());
        let server = tokio::spawn(async move {
            let methods = if explicit_context {
                vec!["host/info", "agent/context/read"]
            } else {
                vec!["host/info", "agent/context/capture", "agent/context/read"]
            };
            for method in methods {
                respond(&listener, |request| {
                    assert_eq!(request["method"], method);
                    let result = match method {
                        "agent/context/capture" => {
                            assert_eq!(request["params"].as_object().unwrap().len(), 2);
                            assert!(request["params"]["pid"].as_u64().unwrap() > 0);
                            assert!(
                                request["params"]["birth"]["startedMicros"]
                                    .as_u64()
                                    .unwrap()
                                    > 0
                            );
                            formatting_context()["context"].clone()
                        }
                        "agent/context/read" => {
                            assert_eq!(
                                request["params"]["caller"],
                                json!({"kind":"captured","contextId":"proven-context"})
                            );
                            formatting_context()
                        }
                        "host/info" => {
                            json!({"homeDirectory":"/fixture/home","hostname":host,"automationsAuthority":null,"speechAvailable":false})
                        }
                        _ => unreachable!(),
                    };
                    json!({"result":result})
                })
                .await;
            }
        });
        let mut command = agent(root.path());
        command
            .env("CODEX_THREAD_ID", "forged-codex")
            .env("CLAUDE_CODE_SESSION_ID", "forged-claude")
            .args([
                "message",
                "parent",
                "Fixture message",
                "--format-only",
                "--delivery-id",
                "proven-format",
            ]);
        if explicit_context {
            command.args(["--caller-context", "proven-context"]);
        }
        let output = command.output().await.unwrap();
        assert!(output.status.success(), "{output:?}");
        assert!(output.stderr.is_empty());
        let envelope = String::from_utf8(output.stdout).unwrap();
        assert!(envelope.contains(&format!("id=\"agent-codex-1700000000000000000-aabbccdd\" provider=\"codex\" host=\"{expected_host}\"")));
        assert!(envelope.contains(
            "tool=\"message_agent\" target=\"agent-codex-1700000000000000000-aabbccdd\""
        ));
        assert!(!envelope.contains("forged"));
        tokio::time::timeout(Duration::from_secs(10), server)
            .await
            .unwrap()
            .unwrap();
    }
}

#[tokio::test]
async fn agent_client_format_only_rejects_unproven_or_peer_host_environment_identity_on_stderr() {
    for peer_host in [false, true] {
        let root = tempfile::tempdir().unwrap();
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        configuration(root.path(), listener.local_addr().unwrap().port());
        let server = tokio::spawn(async move {
            let methods = if peer_host {
                vec!["host/info"]
            } else {
                vec!["host/info", "agent/context/capture"]
            };
            for method in methods {
                respond(&listener, |request| {
                    assert_eq!(request["method"], method);
                    if method == "host/info" {
                        let host = if peer_host {
                            "peer-gateway-host".to_owned()
                        } else {
                            nix::unistd::gethostname()
                                .unwrap()
                                .to_str()
                                .unwrap()
                                .split('.')
                                .next()
                                .unwrap()
                                .to_ascii_lowercase()
                        };
                        json!({"result":{"homeDirectory":"/fixture/home","hostname":host,"automationsAuthority":null,"speechAvailable":false}})
                    } else {
                        json!({"error":{"code":-32003,"message":"No proven local caller","data":{"kind":"unprovenCaller"}}})
                    }
                })
                .await;
            }
        });
        let output = agent(root.path())
            .env("CODEX_THREAD_ID", "forged-thread")
            .args(["message", "parent", "Fixture message", "--format-only"])
            .output()
            .await
            .unwrap();
        assert_eq!(output.status.code(), Some(if peer_host { 2 } else { 4 }));
        assert!(output.stdout.is_empty());
        let diagnostic: Value = serde_json::from_slice(&output.stderr).unwrap();
        if peer_host {
            assert!(
                diagnostic["error"]["message"]
                    .as_str()
                    .unwrap()
                    .contains("another host's gateway")
            );
        } else {
            assert_eq!(diagnostic["error"]["data"]["kind"], "unprovenCaller");
        }
        tokio::time::timeout(Duration::from_secs(10), server)
            .await
            .unwrap()
            .unwrap();
    }
}

#[tokio::test]
async fn agent_client_format_only_reads_scoped_proof_without_bearer_credentials() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("scoped.sock");
    let listener = UnixListener::bind(&path).unwrap();
    let server = tokio::spawn(async move {
        let (mut stream, _) = listener.accept().await.unwrap();
        let mut line = String::new();
        BufReader::new(&mut stream)
            .read_line(&mut line)
            .await
            .unwrap();
        assert_eq!(
            serde_json::from_str::<Value>(&line).unwrap()["method"],
            "readSelf"
        );
        stream
            .write_all(format!("{}\n", json!({"result":formatting_context()})).as_bytes())
            .await
            .unwrap();
    });
    let output = tokio::task::spawn_blocking(move || {
        Command::new(env!("CARGO_BIN_EXE_remote-coder-codex-gateway"))
            .env_clear()
            .env("HOME", root.path())
            .env("RC_AGENT_JOB_SOCKET", path)
            .env("CLAUDE_CODE_SESSION_ID", "forged-claude")
            .args([
                "agent",
                "message",
                "parent",
                "Fixture message",
                "--format-only",
            ])
            .output()
            .unwrap()
    })
    .await
    .unwrap();
    assert!(output.status.success(), "{output:?}");
    assert!(output.stderr.is_empty());
    let envelope = String::from_utf8(output.stdout).unwrap();
    assert!(
        envelope.contains("id=\"agent-codex-1700000000000000000-aabbccdd\" provider=\"codex\"")
    );
    assert!(!envelope.contains("forged"));
    tokio::time::timeout(Duration::from_secs(10), server)
        .await
        .unwrap()
        .unwrap();
}

fn fixture_job(id: &str, agent: &str) -> Value {
    json!({
        "jobId":id,"agentId":agent,"requestFingerprint":null,"createdAtMs":100,
        "updatedAtMs":100,"revision":0,"previousJobId":null,"source":"imported",
        "admissionOrigin":null,"unconfirmedResult":null,"notices":[],
        "spec":{"kind":"known","spec":{"prompt":"fixture","cwd":"/tmp",
            "settings":{"provider":"claude","model":"opus","effort":"high","fast":false},
            "toolScope":{"kind":"full"},"title":null}},
        "recipient":{"kind":"none"},"execution":{"kind":"admitted"},"stop":{"kind":"notRequested"}
    })
}

#[tokio::test]
async fn agent_client_resume_agent_id_continues_latest_but_explicit_stale_jobs_stay_fenced() {
    let root = tempfile::tempdir().unwrap();
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    configuration(root.path(), listener.local_addr().unwrap().port());
    let first = "agent-claude-1793127141860775000-00000001";
    let stale = "agent-claude-1793127141860775000-00000002";
    let latest = "agent-claude-1793127141860775000-00000003";
    let next = "agent-claude-1793127141860775000-00000004";
    let server = tokio::spawn(async move {
        let job = |id: &str| fixture_job(id, first);
        for target in [first, stale] {
            let mut source_id = target;
            for method in if target == first {
                vec![
                    "agent/cluster/resolve",
                    "agent/jobs/read",
                    "agent/jobs/read",
                    "agent/jobs/continue",
                ]
            } else {
                vec![
                    "agent/cluster/resolve",
                    "agent/jobs/read",
                    "agent/jobs/continue",
                ]
            } {
                respond(&listener, |request| {
                    assert_eq!(request["method"], method);
                    if method == "agent/cluster/resolve" {
                        json!({"result":{"ownerHostId":"fixture-host","jobId":target,"agentId":first,"local":true}})
                    } else if method == "agent/jobs/read" {
                        assert_eq!(request["params"]["jobId"], source_id);
                        let result = json!({"job":job(source_id),"agent":{
                            "agentId":first,"conversation":{"kind":"unknown","reason":"fixture"},
                            "origin":{"kind":"topLevel"},"toolScope":{"kind":"full"},
                            "originJobId":first,"latestJobId":latest
                        }});
                        source_id = latest;
                        json!({"result":result})
                    } else {
                        let expected = if target == first { latest } else { stale };
                        assert_eq!(request["params"]["expectedPreviousJobId"], expected);
                        if target == first {
                            let mut continued = job(next);
                            continued["previousJobId"] = json!(latest);
                            json!({"result":{"protocol":1,"ownerHostId":"fixture-host","jobId":next,"address":null,"state":"waiting","incarnation":"fixture-incarnation","job":continued,"duplicate":false}})
                        } else {
                            json!({"error":{"code":-32603,"message":"Continue target was superseded"}})
                        }
                    }
                })
                .await;
            }
        }
        respond(&listener, |request| {
            assert_eq!(request["method"], "agent/cluster/resolve");
            assert_eq!(request["params"]["target"], latest);
            json!({"result":{"ownerHostId":"fixture-host","jobId":latest,"agentId":first,"local":true}})
        })
        .await;
        respond(&listener, |request| {
            assert_eq!(request["method"], "agent/jobs/stop");
            assert_eq!(request["params"]["jobId"], latest);
            assert_eq!(request["params"]["mutationId"], "local-stop");
            json!({"result":{"stopped":true}})
        })
        .await;
        respond(&listener, |request| {
            assert_eq!(request["method"], "agent/cluster/resolve");
            json!({"result":{"ownerHostId":"fixture-host","jobId":latest,"agentId":first,"local":true}})
        })
        .await;
        respond(&listener, |request| {
            assert_eq!(request["method"], "agent/jobs/message");
            assert_eq!(
                request["params"]["target"],
                json!({"kind":"selector","selector":latest})
            );
            assert_eq!(request["params"]["caller"], json!({"kind":"operator"}));
            json!({"result":{"deliveryId":"local-message","deliveryState":{"kind":"accepted","receipt":"fixture"}}})
        })
        .await;
    });
    for target in [first, stale] {
        let output = agent(root.path())
            .args([
                "spawn",
                "--resume",
                target,
                "Continue fixture",
                "--operator",
                "--json",
                "--job-id",
                next,
            ])
            .output()
            .await
            .unwrap();
        if target == first {
            assert!(output.status.success(), "{output:?}");
            assert!(output.stderr.is_empty());
            let receipt: Value = serde_json::from_slice(&output.stdout).unwrap();
            assert_eq!(receipt["previous_run_id"], latest);
        } else {
            assert_eq!(output.status.code(), Some(4));
            assert!(output.stdout.is_empty());
            let error: Value = serde_json::from_slice(&output.stderr).unwrap();
            assert_eq!(error["error"]["message"], "Continue target was superseded");
        }
    }
    let output = agent(root.path())
        .args(["stop", latest, "--mutation-id", "local-stop"])
        .output()
        .await
        .unwrap();
    assert!(output.status.success(), "{output:?}");
    assert!(output.stderr.is_empty());
    let receipt: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(receipt["stopped"], true);
    let output = agent(root.path())
        .args([
            "message",
            latest,
            "Local message",
            "--operator",
            "--delivery-id",
            "local-message",
        ])
        .output()
        .await
        .unwrap();
    assert!(output.status.success(), "{output:?}");
    server.await.unwrap();
}
