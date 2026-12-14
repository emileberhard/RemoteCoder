use serde_json::{Value, json};

use super::routes::{SUBSCRIPTION, TurnLaunch};
use super::store::{
    Header, Step, StepKind, ThreadRecord, ToolDetails, ToolProjection, ToolStatus, TurnKind,
    TurnRecord, TurnStatus,
};
use crate::providers::tool_items::{self, CommandExecution, McpCall};

pub(super) const MODEL_PROVIDER: &str = "antigravity";
pub(super) const WEB_SEARCH_TOOL: &str = "search_web";
pub(super) const READ_FILE_TOOL: &str = "read_file";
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
        "reasoningEffort": header.applied_effort.clone().unwrap_or_else(|| (!header.effort.is_empty()).then(|| header.effort.clone())),
        "rcSelectedEffort": header.effort,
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
    input_item(
        &turn.user_item_id,
        &turn.input,
        turn.image_count,
        turn.client_id.as_deref(),
        &turn.dictation_delivery,
    )
}

fn input_item(
    id: &str,
    text: &str,
    image_count: u8,
    client_id: Option<&str>,
    delivery: &[crate::providers::dictation::Delivery],
) -> Value {
    let mut item = json!({
        "type": "userMessage",
        "id": id,
        "content": [{"type": "text", "text": text, "textElements": []}],
    });
    for _ in 0..image_count {
        if let Some(content) = item["content"].as_array_mut() {
            content.push(json!({"type": "text", "text": "[Image attachment]", "textElements": []}));
        }
    }
    if let Some(client_id) = client_id {
        item["clientId"] = json!(client_id);
    }
    if !delivery.is_empty() {
        item["rcDictationDelivery"] = json!(delivery);
    }
    item
}

pub(super) fn agent_item(turn: &TurnRecord) -> Value {
    json!({"type": "agentMessage", "id": turn.agent_item_id, "text": turn.reply})
}

pub(super) fn step_item(turn: &TurnRecord, index: usize) -> Value {
    let step = &turn.steps[index];
    match &step.kind {
        StepKind::Steer {
            input,
            image_count,
            client_id,
            dictation_delivery,
            ..
        } => input_item(
            &step.id,
            input,
            *image_count,
            client_id.as_deref(),
            dictation_delivery,
        ),
        StepKind::Thought { text } => {
            let summary: Vec<&str> = (!text.is_empty())
                .then_some(text.as_str())
                .into_iter()
                .collect();
            json!({"type": "reasoning", "id": step.id, "summary": summary, "content": []})
        }
        StepKind::Compaction => json!({"type": "contextCompaction", "id": step.id}),
        StepKind::ActivityLimit => json!({
            "type": "dynamicToolCall", "id": step.id, "namespace": Value::Null,
            "tool": "Later activity in this turn is not shown",
            "status": "completed", "arguments": {}, "success": true, "rcActivityLimit": true,
        }),
        StepKind::Message { .. } => {
            json!({"type": "agentMessage", "id": step.id, "text": turn.message_text(index)})
        }
        StepKind::Search {
            status: ToolStatus::Failed,
            ..
        } if step
            .tool_details
            .as_ref()
            .and_then(|details| details.projection.as_ref())
            .is_none() =>
        {
            tool_item(step, WEB_SEARCH_TOOL, ToolStatus::Failed, false)
        }
        StepKind::Search { query, status, .. } => {
            let mut action = json!({"type": "search", "query": query, "queries": Value::Null});
            if let Some(details) = &step.tool_details {
                if !details.arguments.is_null() {
                    action["arguments"] = details.arguments.clone();
                }
                if let Some(output) = &details.output {
                    action["output"] = json!(output);
                }
            }
            if *status == ToolStatus::Failed {
                action["status"] = json!("failed");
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
        let legacy;
        let projection = match &details.projection {
            Some(projection) => projection,
            None if details.cwd.is_some() => &ToolProjection::Command,
            None if details.edit && details.path.is_some() => &ToolProjection::File,
            None => {
                legacy = super::timeline::mcp_name(tool)
                    .map(|(server, tool)| ToolProjection::Mcp {
                        server: server.into(),
                        tool: tool.into(),
                    })
                    .unwrap_or(ToolProjection::Dynamic);
                &legacy
            }
        };
        match projection {
            ToolProjection::Command => {
                return CommandExecution {
                    id: &step.id,
                    command: details.arguments["CommandLine"]
                        .as_str()
                        .or(details.title.as_deref())
                        .unwrap_or(tool),
                    cwd: details.cwd.as_deref().unwrap_or_default(),
                    process_id: details.process_id.as_deref(),
                    status: status_name,
                    output: details.output.as_deref(),
                    exit_code: details.exit_code,
                    duration_ms: duration,
                }
                .item();
            }
            ToolProjection::File => {
                let diff = details.diff.as_deref().or_else(|| {
                    details
                        .projection
                        .is_none()
                        .then_some(details.output.as_deref())
                        .flatten()
                });
                return tool_items::file_change(
                    &step.id,
                    details.path.as_deref().unwrap_or_default(),
                    details.added,
                    diff,
                    status_name,
                );
            }
            ToolProjection::Mcp { server, tool } => {
                let mut arguments = details.arguments.clone();
                if arguments["title"].is_null()
                    && let Some(title) = &details.title
                {
                    if arguments.is_null() {
                        arguments = json!({});
                    }
                    arguments["title"] = json!(title);
                }
                let fallback = (status == ToolStatus::Completed)
                    .then_some(details.output.as_ref()).flatten()
                    .map(|text| json!({"content": [{"type": "text", "text": text}], "structuredContent": null}));
                let error = (status == ToolStatus::Failed).then(|| {
                    details
                        .output
                        .as_deref()
                        .or_else(|| {
                            details.result.as_ref().and_then(|result| {
                                result.pointer("/content/0/text").and_then(Value::as_str)
                            })
                        })
                        .unwrap_or("Antigravity reported a tool failure")
                });
                let mut item = McpCall {
                    id: &step.id,
                    server,
                    tool,
                    status: status_name,
                    arguments: &arguments,
                    result: details.result.as_ref().or(fallback.as_ref()),
                    error,
                    duration_ms: duration,
                }
                .item();
                if let Some(media) = &details.media {
                    item["rcMedia"] = media.clone();
                }
                return item;
            }
            ToolProjection::Dynamic => {}
        }
    }
    let details = step.tool_details.as_deref();
    if let Some(item) = details.and_then(|details| image_view(step, tool, status, details)) {
        return item;
    }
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
    if let Some(media) = details.and_then(|entry| entry.media.clone()) {
        item["rcMedia"] = media;
    }
    item
}

fn image_view(step: &Step, tool: &str, status: ToolStatus, details: &ToolDetails) -> Option<Value> {
    let path = details
        .path
        .as_deref()
        .filter(|path| std::path::Path::new(path).is_absolute())?;
    let viewed = tool == READ_FILE_TOOL
        && status == ToolStatus::Completed
        && super::timeline::image_type(path).is_some();
    viewed.then(|| {
        let mut item = json!({"type": "imageView", "id": step.id, "path": path});
        if let Some(media) = &details.media {
            item["rcMedia"] = media.clone();
        }
        item
    })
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
    let mut items: Vec<_> = (turn.kind == TurnKind::User)
        .then(|| user_item(turn))
        .into_iter()
        .collect();
    items.extend(reply_items(turn).into_iter().map(|(_, item, _, _)| item));
    items
}

pub(super) fn turn(turn: &TurnRecord, items: Vec<Value>, view: &str) -> Value {
    let mut value = json!({
        "id": turn.id,
        "items": items,
        "itemsView": view,
        "status": turn.status.wire(),
        "error": turn_error(turn),
        "rcInferenceRoute": turn.inference_route,
        "startedAt": turn.started_at_ms.div_euclid(1000),
        "completedAt": turn.completed_at_ms.map(|ms| ms.div_euclid(1000)),
        "durationMs": turn.completed_at_ms.map(|ms| (ms - turn.started_at_ms).max(0)),
    });
    mark_compaction(turn, &mut value);
    value
}

fn mark_compaction(turn: &TurnRecord, value: &mut Value) {
    if turn.kind == TurnKind::Compaction {
        value["rcCompaction"] = json!(true);
    }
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
        if turn.kind == TurnKind::User {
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
        }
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
    let mut value = notification(
        "turn/started",
        json!({
            "threadId": thread_id,
            "turn": {
                "id": turn.id, "items": [], "itemsView": "full",
                "startedAt": turn.started_at_ms.div_euclid(1000),
                "startedAtMs": turn.started_at_ms,
                "status": "inProgress",
                "rcInferenceRoute": turn.inference_route,
                "rcTurnDiagnostics": {
                    "model": turn.selection.as_ref().map(|selection| &selection.model),
                    "effort": turn.applied_effort,
                },
                "rcResumed": turn.restart.is_some(),
            },
        }),
    );
    mark_compaction(turn, &mut value["params"]["turn"]);
    value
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
        "rcInferenceRoute": turn.inference_route,
        "rcTurnDiagnostics": {
            "model": turn.selection.as_ref().map(|selection| &selection.model),
            "effort": turn.applied_effort,
            "inferenceRoute": turn.launch.as_ref().map(|launch| match launch {
                TurnLaunch::Native => SUBSCRIPTION,
                TurnLaunch::Router { route } => route.as_str(),
            }),
            "servingProvider": turn.serving_provider,
            "compactions": turn.compactions,
            "hiddenSteps": turn.hidden_steps.unwrap_or(0),
            "activityHidden": turn.hidden_steps.is_some(),
            "failureClass": turn.failure_class,
        },
    });
    mark_compaction(turn, &mut value);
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
