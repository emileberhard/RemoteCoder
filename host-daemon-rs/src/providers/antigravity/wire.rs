use serde_json::{Value, json};

use super::store::{Header, ThreadRecord, TurnRecord, TurnStatus};

pub(super) const MODEL_PROVIDER: &str = "antigravity";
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

pub(super) fn turn_items(turn: &TurnRecord) -> Vec<Value> {
    let mut items = vec![user_item(turn)];
    if !turn.reply.is_empty() {
        items.push(agent_item(turn));
    }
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
        if !turn.reply.is_empty() {
            let mut entry = json!({
                "startedAtMs": turn.started_at_ms,
                "isComplete": turn.status != TurnStatus::InProgress,
                "turnId": turn.id,
                "item": agent_item(turn),
            });
            if let Some(completed) = turn.completed_at_ms {
                entry["completedAtMs"] = json!(completed);
            }
            entries.push(ItemEntry {
                id: turn.agent_item_id.clone(),
                value: entry,
            });
        }
    }
    entries
}

pub(super) fn notification(method: &str, params: Value) -> Value {
    json!({"method": method, "params": params})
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

pub(super) fn name_updated(thread_id: &str, name: &str) -> Value {
    notification(
        "thread/name/updated",
        json!({"threadId": thread_id, "threadName": name}),
    )
}
