use super::super::tests::{
    isolated_agent, next_notification, placeholder_runtime, request, silent_wake_turn,
};
use super::*;
use crate::providers::claude::ClaudeUserInput;
use crate::providers::claude::supervisor::input_writer::InputWriter;
use serde_json::Value;
use std::process::Stdio;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::sync::mpsc;
use tokio_util::sync::CancellationToken;

const TURN: &str = "running-turn";

fn message_start() -> Value {
    json!({"type":"stream_event", "event":{"type":"message_start", "message":{"id":"msg_1"}}})
}

fn message_stop() -> Value {
    json!({"type":"stream_event", "event":{"type":"message_stop"}})
}

fn tool(id: &str, name: &str) -> Value {
    json!({"type":"assistant", "message":{"id":"msg_1", "content":[
        {"type":"tool_use", "id":id, "name":name, "input":{"command":"sleep 20"}}
    ]}})
}

fn started(id: &str, task_type: &str) -> Value {
    json!({"type":"system", "subtype":"task_started", "task_id":format!("task-{id}"),
        "tool_use_id":id, "task_type":task_type})
}

fn finished(id: &str) -> Value {
    json!({"type":"user", "message":{"role":"user", "content":[
        {"type":"tool_result", "tool_use_id":id, "content":"done"}
    ]}})
}

fn frames_moving_tools(runtime: &mut ClaudeRuntime, frames: &[Value]) -> Vec<String> {
    frames
        .iter()
        .flat_map(|frame| {
            runtime
                .running_turn_mut()
                .expect("running turn")
                .translate_frame(frame);
            runtime.claim_tool_moves()
        })
        .collect()
}

#[tokio::test]
async fn a_waiting_message_moves_tools_only_when_claude_is_idle_and_every_open_tool_can_move() {
    let mut runtime = placeholder_runtime(&request("claude_a", false));
    runtime.active_turn = Some(silent_wake_turn(TURN));
    let bash = |id| [tool(id, "Bash"), started(id, "local_bash")];
    assert!(frames_moving_tools(&mut runtime, &bash("no-message")).is_empty());
    frames_moving_tools(&mut runtime, &[finished("no-message")]);

    runtime
        .input
        .send_input(&ClaudeUserInput {
            client_id: Some("steer".into()),
            ..ClaudeUserInput::text("change of plan")
        })
        .await
        .unwrap();
    let turn = runtime.running_turn_mut().unwrap();
    turn.waiting_messages.push("steer".into());

    let steps: [(&str, Vec<Value>, &[&str]); 9] = [
        (
            "generating",
            [vec![message_start()], bash("shell").to_vec()].concat(),
            &[],
        ),
        ("generated", vec![message_stop()], &["shell"]),
        ("asked once", vec![message_stop()], &[]),
        (
            "second command still queued behind the first",
            vec![
                finished("shell"),
                tool("first", "Bash"),
                tool("second", "Bash"),
                started("first", "local_bash"),
            ],
            &[],
        ),
        (
            "second command running",
            vec![finished("first"), started("second", "local_bash")],
            &["second"],
        ),
        (
            "beside an MCP call",
            vec![
                finished("second"),
                tool("mcp", "mcp__remotecoder__notify_user"),
                tool("agent", "Agent"),
                started("agent", "local_agent"),
            ],
            &[],
        ),
        ("MCP call done", vec![finished("mcp")], &["agent"]),
        (
            "an untested task kind",
            vec![
                finished("agent"),
                tool("other", "Workflow"),
                started("other", "local_workflow"),
            ],
            &[],
        ),
        (
            "a task of another tool",
            vec![started("inner-shell", "local_bash")],
            &[],
        ),
    ];
    for (step, frames, moved) in steps {
        assert_eq!(frames_moving_tools(&mut runtime, &frames), moved, "{step}");
    }

    frames_moving_tools(&mut runtime, &[finished("other")]);
    runtime.input.unconsumed().take(&["steer"]);
    assert!(frames_moving_tools(&mut runtime, &bash("after-delivery")).is_empty());
}

#[tokio::test]
async fn a_steer_moves_the_running_command_and_stays_in_its_turn_until_claude_takes_it() {
    for (reply, result) in [
        (
            json!({"subtype":"success", "response":{"backgrounded":true}}),
            "Command was manually backgrounded by user with ID: task-shell.",
        ),
        (
            json!({"subtype":"error", "error":"Unsupported control request subtype: background_tasks"}),
            "done",
        ),
    ] {
        let (sender, mut events) = mpsc::channel(64);
        let (_home, agent) = isolated_agent(sender);
        let mut stream = tokio::process::Command::new("/bin/cat")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .process_group(0)
            .kill_on_drop(true)
            .spawn()
            .unwrap();
        let group = i32::try_from(stream.id().unwrap()).unwrap();
        let mut claude = stream.stdin.take().unwrap();
        let (writer, reader) = tokio::io::duplex(4096);
        let mut written = BufReader::new(reader).lines();
        let mut runtime = placeholder_runtime(&request("claude_a", false));
        runtime.process_group_id = group;
        runtime.input = InputWriter::spawn(writer);
        runtime.active_turn = Some(silent_wake_turn(TURN));
        let input = runtime.input.clone();
        agent
            .runtimes
            .lock()
            .await
            .insert("claude_a".into(), runtime);
        let reading = tokio::spawn(Arc::clone(&agent).read_runtime_stream(
            "claude_a".into(),
            group,
            stream.stdout.take().unwrap(),
            CancellationToken::new(),
        ));
        let mut emit = async |frames: &[Value]| {
            for frame in frames {
                claude
                    .write_all(format!("{frame}\n").as_bytes())
                    .await
                    .unwrap();
            }
        };

        emit(&[tool("shell", "Bash")]).await;
        assert_eq!(
            next_notification(&mut events).await["method"],
            "item/started"
        );
        agent
            .steer(
                "claude_a",
                TURN,
                &ClaudeUserInput {
                    client_id: Some("steer".into()),
                    ..ClaudeUserInput::text("change of plan")
                },
                RunningTools::MoveToBackground,
            )
            .await
            .unwrap();
        let mut sent = async || -> Value {
            serde_json::from_str(&written.next_line().await.unwrap().unwrap()).unwrap()
        };
        assert_eq!(sent().await["uuid"], "steer");
        emit(&[started("shell", "local_bash")]).await;
        let control = sent().await;
        assert_eq!(
            control["request"],
            json!({"subtype":"background_tasks", "tool_use_id":"shell"})
        );
        assert!(input.unconsumed().holds("steer"));

        let mut reply = reply;
        reply["request_id"] = control["request_id"].clone();
        emit(&[
            json!({"type":"control_response", "response":reply}),
            json!({"type":"user", "message":{"role":"user", "content":[
                {"type":"tool_result", "tool_use_id":"shell", "content":result}
            ]}}),
            json!({"type":"user", "uuid":"steer", "message":{"role":"user", "content":"change of plan"}}),
            json!({"type":"assistant", "message":{"id":"msg_2", "content":[
                {"type":"text", "text":"New plan."}
            ]}}),
            json!({"type":"result", "subtype":"success", "is_error":false}),
        ])
        .await;
        let mut seen = Vec::new();
        while seen
            .last()
            .is_none_or(|event: &Value| event["method"] != "turn/completed")
        {
            seen.push(next_notification(&mut events).await);
        }
        let items = seen
            .iter()
            .filter(|event| event["method"] == "item/completed")
            .map(|event| event["params"]["item"]["type"].as_str().unwrap())
            .collect::<Vec<_>>();
        assert_eq!(items, ["commandExecution", "userMessage", "agentMessage"]);
        assert_eq!(seen[0]["params"]["item"]["aggregatedOutput"], result);
        let completed = &seen.last().unwrap()["params"]["turn"];
        assert_eq!(
            (&completed["id"], &completed["status"]),
            (&json!(TURN), &json!("completed"))
        );
        assert!(!input.unconsumed().holds("steer"));
        reading.abort();
    }
}
