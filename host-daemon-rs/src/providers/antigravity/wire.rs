use serde_json::{Value, json};

use super::store::{Header, Step, StepKind, ThreadRecord, ToolStatus, TurnRecord, TurnStatus};

pub(super) const MODEL_PROVIDER: &str = "antigravity";
pub(super) const WEB_SEARCH_TOOL: &str = "search_web";
const DECLINED_TOOL: &str =
    "RemoteCoder declined this tool; Gemini chats here cannot run commands or change files";
const MODEL_ID_PREFIX: &str = "antigravity/";

pub(super) fn model_id(native_model: &str) -> String {
    format!("{MODEL_ID_PREFIX}{native_model}")
}

pub(super) fn native_model(model_id: &str) -> Option<&str> {
    model_id.strip_prefix(MODEL_ID_PREFIX)
}

pub(super) fn thread(header: &Header, turns: Vec<Value>) -> Value {
    let preview = header
        .title
        .clone()
        .or_else(|| {
            header
                .first_input
                .as_deref()
                .map(|input| crate::prompt_summary::prompt_summary(input).to_string())
        })
        .unwrap_or_default();
    json!({
        "id": header.thread_id,
        "preview": preview.chars().take(200).collect::<String>(),
        "name": header.title,
        "modelProvider": MODEL_PROVIDER,
        "model": model_id(&header.model),
        "reasoningEffort": header.effort,
        "createdAt": header.created_at,
        "updatedAt": header.updated_at,
        "lastTurnCompletedAt": header.last_completed_at,
        "path": Value::Null,
        "cwd": header.cwd,
        "cliVersion": "",
        "source": "appServer",
        "status": {"type": "notLoaded"},
        "ephemeral": false,
        "turns": turns,
    })
}

pub(super) fn user_item(turn: &TurnRecord) -> Value {
    let mut item = json!({
        "type": "userMessage",
        "id": turn.user_item_id,
        "content": [{"type": "text", "text": turn.input, "textElements": []}],
    });
    if let Some(client_id) = &turn.client_id {
        item["clientId"] = json!(client_id);
    }
    item
}

pub(super) fn agent_item(turn: &TurnRecord) -> Value {
    json!({"type": "agentMessage", "id": turn.agent_item_id, "text": turn.reply})
}

pub(super) fn step_item(turn: &TurnRecord, index: usize) -> Value {
    let step = &turn.steps[index];
    match &step.kind {
        StepKind::Thought { text } => {
            let summary: Vec<&str> = (!text.is_empty())
                .then_some(text.as_str())
                .into_iter()
                .collect();
            json!({"type": "reasoning", "id": step.id, "summary": summary, "content": []})
        }
        StepKind::Message { .. } => {
            json!({"type": "agentMessage", "id": step.id, "text": turn.message_text(index)})
        }
        StepKind::Search {
            status: ToolStatus::Failed,
            ..
        } => tool_item(step, WEB_SEARCH_TOOL, ToolStatus::Failed, false),
        StepKind::Search { query, .. } => {
            let mut action = json!({"type": "search", "query": query, "queries": Value::Null});
            if let Some(details) = &step.tool_details {
                if !details.arguments.is_null() {
                    action["arguments"] = details.arguments.clone();
                }
                if let Some(output) = &details.output {
                    action["output"] = json!(output);
                }
            }
            json!({"type": "webSearch", "id": step.id, "query": query, "action": action})
        }
        StepKind::Tool {
            tool,
            status,
            declined,
            ..
        } => tool_item(step, tool, *status, *declined),
    }
}

fn tool_item(step: &Step, tool: &str, status: ToolStatus, declined: bool) -> Value {
    let status_name = match status {
        ToolStatus::InProgress => "inProgress",
        ToolStatus::Completed => "completed",
        ToolStatus::Failed => "failed",
    };
    let duration = step
        .completed_at_ms
        .map(|ended| (ended - step.started_at_ms).max(0));
    if let Some(details) = &step.tool_details {
        if let Some(cwd) = &details.cwd {
            return json!({
                "type": "commandExecution", "id": step.id,
                "command": details.arguments["CommandLine"].as_str().or(details.title.as_deref()).unwrap_or(tool),
                "cwd": cwd, "status": status_name, "commandActions": [],
                "aggregatedOutput": details.output, "exitCode": details.exit_code, "durationMs": duration,
            });
        }
        if details.edit
            && let Some(path) = &details.path
        {
            let kind = if details.added {
                json!({"type": "add"})
            } else {
                json!({"type": "update", "movePath": null})
            };
            return json!({
                "type": "fileChange", "id": step.id, "status": status_name,
                "changes": [{"path": path, "kind": kind, "diff": details.output}],
            });
        }
        let remote_tool = tool
            .strip_prefix("mcp_remotecoder_")
            .map(|name| format!("mcp__{}__{name}", crate::agents::tools::NAMESPACE));
        if let Some(tool) = remote_tool
            .as_deref()
            .or_else(|| tool.starts_with("mcp__").then_some(tool))
        {
            let outcome = match status {
                ToolStatus::InProgress => {
                    crate::providers::claude::translate::tools::ToolOutcome::InProgress
                }
                _ => crate::providers::claude::translate::tools::ToolOutcome::Finished {
                    is_error: status == ToolStatus::Failed,
                    result_text: details.output.clone(),
                    tool_use_result: None,
                    duration_ms: duration,
                    images: Vec::new(),
                },
            };
            return crate::providers::claude::translate::tools::tool_item(
                &step.id,
                tool,
                &details.arguments,
                "",
                outcome,
            );
        }
    }
    let details = step.tool_details.as_deref();
    let mut item = json!({
        "type": "dynamicToolCall", "id": step.id, "namespace": Value::Null,
        "tool": details.filter(|_| tool != WEB_SEARCH_TOOL)
            .and_then(|entry| entry.title.as_deref()).unwrap_or(tool),
        "status": status_name,
        "arguments": details.map(|entry| entry.arguments.clone()).unwrap_or_else(|| json!({})),
    });
    if status != ToolStatus::InProgress {
        item["success"] = json!(status == ToolStatus::Completed);
    }
    let text = if declined {
        Some(DECLINED_TOOL)
    } else {
        details.and_then(|entry| entry.output.as_deref())
    };
    if let Some(text) = text {
        item["contentItems"] = json!([{"type": "inputText", "text": text}]);
    }
    if let Some(duration) = duration {
        item["durationMs"] = json!(duration);
    }
    item
}

fn reply_items(turn: &TurnRecord) -> Vec<(String, Value, i64, Option<i64>)> {
    if turn.steps.is_empty() {
        let completed = turn.completed_at_ms;
        return (!turn.reply.is_empty())
            .then(|| {
                (
                    turn.agent_item_id.clone(),
                    agent_item(turn),
                    turn.started_at_ms,
                    completed,
                )
            })
            .into_iter()
            .collect();
    }
    turn.steps
        .iter()
        .enumerate()
        .map(|(index, step)| {
            (
                step.id.clone(),
                step_item(turn, index),
                step.started_at_ms,
                step.completed_at_ms,
            )
        })
        .collect()
}

pub(super) fn turn_items(turn: &TurnRecord) -> Vec<Value> {
    let mut items = vec![user_item(turn)];
    items.extend(reply_items(turn).into_iter().map(|(_, item, _, _)| item));
    items
}

pub(super) fn turn(turn: &TurnRecord, items: Vec<Value>, view: &str) -> Value {
    json!({
        "id": turn.id,
        "items": items,
        "itemsView": view,
        "status": turn.status.wire(),
        "error": turn_error(turn),
        "startedAt": turn.started_at_ms.div_euclid(1000),
        "completedAt": turn.completed_at_ms.map(|ms| ms.div_euclid(1000)),
        "durationMs": turn.completed_at_ms.map(|ms| (ms - turn.started_at_ms).max(0)),
    })
}

fn turn_error(turn: &TurnRecord) -> Value {
    match (&turn.error, turn.status) {
        (Some(message), TurnStatus::Failed | TurnStatus::Interrupted) => {
            json!({"message": message, "codexErrorInfo": null, "additionalDetails": null})
        }
        _ => Value::Null,
    }
}

pub(super) fn full_turns(record: &ThreadRecord) -> Vec<Value> {
    record
        .turns
        .iter()
        .map(|record| turn(record, turn_items(record), "full"))
        .collect()
}

pub(super) struct ItemEntry {
    pub(super) id: String,
    pub(super) value: Value,
}

pub(super) fn item_entries(record: &ThreadRecord, turn_id: Option<&str>) -> Vec<ItemEntry> {
    let mut entries = Vec::new();
    for turn in &record.turns {
        if turn_id.is_some_and(|wanted| wanted != turn.id) {
            continue;
        }
        entries.push(ItemEntry {
            id: turn.user_item_id.clone(),
            value: json!({
                "startedAtMs": turn.started_at_ms,
                "completedAtMs": turn.started_at_ms,
                "isComplete": true,
                "turnId": turn.id,
                "item": user_item(turn),
            }),
        });
        for (id, item, started, completed) in reply_items(turn) {
            let mut entry = json!({
                "startedAtMs": started,
                "isComplete": completed.is_some() || turn.status != TurnStatus::InProgress,
                "turnId": turn.id,
                "item": item,
            });
            if let Some(completed) = completed.or(turn.completed_at_ms) {
                entry["completedAtMs"] = json!(completed);
            }
            entries.push(ItemEntry { id, value: entry });
        }
    }
    entries
}

pub(super) fn notification(method: &str, params: Value) -> Value {
    json!({"method": method, "params": params})
}

pub(super) fn status_changed(status: Value) -> Value {
    notification("antigravity/status/changed", status)
}

pub(super) fn turn_started(thread_id: &str, turn: &TurnRecord) -> Value {
    notification(
        "turn/started",
        json!({
            "threadId": thread_id,
            "turn": {
                "id": turn.id, "items": [], "itemsView": "full",
                "startedAt": turn.started_at_ms.div_euclid(1000),
                "startedAtMs": turn.started_at_ms,
                "status": "inProgress",
            },
        }),
    )
}

pub(super) fn turn_completed(thread_id: &str, turn: &TurnRecord) -> Value {
    let completed = turn.completed_at_ms.unwrap_or(turn.started_at_ms);
    let mut value = json!({
        "id": turn.id, "items": [], "itemsView": "full",
        "startedAt": turn.started_at_ms.div_euclid(1000),
        "startedAtMs": turn.started_at_ms,
        "completedAt": completed.div_euclid(1000),
        "completedAtMs": completed,
        "durationMs": (completed - turn.started_at_ms).max(0),
        "status": turn.status.wire(),
    });
    let error = turn_error(turn);
    if !error.is_null() {
        value["error"] = error;
    }
    notification(
        "turn/completed",
        json!({"threadId": thread_id, "turn": value}),
    )
}

pub(super) fn item_started(thread_id: &str, turn_id: &str, item: Value, at_ms: i64) -> Value {
    notification(
        "item/started",
        json!({"item": item, "startedAtMs": at_ms, "threadId": thread_id, "turnId": turn_id}),
    )
}

pub(super) fn item_completed(thread_id: &str, turn_id: &str, item: Value, at_ms: i64) -> Value {
    notification(
        "item/completed",
        json!({"item": item, "completedAtMs": at_ms, "threadId": thread_id, "turnId": turn_id}),
    )
}

pub(super) fn agent_delta(thread_id: &str, turn_id: &str, item_id: &str, delta: &str) -> Value {
    notification(
        "item/agentMessage/delta",
        json!({"threadId": thread_id, "turnId": turn_id, "itemId": item_id, "delta": delta}),
    )
}

pub(super) fn thought_delta(thread_id: &str, turn_id: &str, item_id: &str, delta: &str) -> Value {
    notification(
        "item/reasoning/summaryTextDelta",
        json!({"threadId": thread_id, "turnId": turn_id, "itemId": item_id, "delta": delta, "summaryIndex": 0}),
    )
}

pub(super) fn context_usage(thread_id: &str, turn_id: &str, used: u64, size: u64) -> Value {
    let used = json!({"totalTokens": used});
    notification(
        "thread/tokenUsage/updated",
        json!({
            "threadId": thread_id,
            "turnId": turn_id,
            "tokenUsage": {"total": used, "last": used, "modelContextWindow": size},
        }),
    )
}

pub(super) fn name_updated(thread_id: &str, name: &str) -> Value {
    notification(
        "thread/name/updated",
        json!({"threadId": thread_id, "threadName": name}),
    )
}
