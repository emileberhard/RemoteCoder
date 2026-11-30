use serde_json::{Value, json};

use super::store::{
    MAX_CALL_ID_BYTES, MAX_SEARCH_QUERY_BYTES, MAX_THOUGHT_BYTES, Step, StepKind, ToolStatus,
    TurnRecord,
};
use super::{bounded_prefix, wire};

const MAX_TOOL_LABEL_BYTES: usize = 64;

pub(super) fn message_chunk(
    thread_id: &str,
    turn: &mut TurnRecord,
    text: &str,
    now_ms: i64,
) -> Vec<Value> {
    let mut out = Vec::new();
    let index = match turn.open_stream() {
        Some(step) if matches!(step.kind, StepKind::Message { .. }) => turn.steps.len() - 1,
        _ => {
            out.extend(close_stream(thread_id, turn, now_ms));
            let first = !turn
                .steps
                .iter()
                .any(|step| matches!(step.kind, StepKind::Message { .. }));
            let id = if first {
                turn.agent_item_id.clone()
            } else {
                crate::ids::new_session_uuid()
            };
            let start = turn.reply.len();
            out.push(start_step(
                thread_id,
                turn,
                id,
                StepKind::Message { start },
                now_ms,
            ));
            turn.steps.len() - 1
        }
    };
    turn.reply.push_str(text);
    out.push(wire::agent_delta(
        thread_id,
        &turn.id,
        &turn.steps[index].id,
        text,
    ));
    out
}

pub(super) fn thought_chunk(
    thread_id: &str,
    turn: &mut TurnRecord,
    text: &str,
    now_ms: i64,
) -> Vec<Value> {
    let room = MAX_THOUGHT_BYTES.saturating_sub(turn.thought_bytes());
    let kept = bounded_prefix(text, room);
    let mut out = Vec::new();
    if kept.is_empty() {
        return out;
    }
    let index = match turn.open_stream() {
        Some(step) if matches!(step.kind, StepKind::Thought { .. }) => turn.steps.len() - 1,
        _ if !turn.has_room_for_activity() => return out,
        _ => {
            out.extend(close_stream(thread_id, turn, now_ms));
            out.push(start_step(
                thread_id,
                turn,
                crate::ids::new_session_uuid(),
                StepKind::Thought {
                    text: String::new(),
                },
                now_ms,
            ));
            turn.steps.len() - 1
        }
    };
    let step = &mut turn.steps[index];
    if let StepKind::Thought { text } = &mut step.kind {
        text.push_str(kept);
    }
    out.push(wire::thought_delta(thread_id, &turn.id, &step.id, kept));
    out
}

pub(super) fn tool_update(
    thread_id: &str,
    cwd: &std::path::Path,
    turn: &mut TurnRecord,
    update: &Value,
    now_ms: i64,
) -> Vec<Value> {
    let mut out = Vec::new();
    let Some(call_id) = update
        .get("toolCallId")
        .and_then(Value::as_str)
        .filter(|id| !id.is_empty() && id.len() <= MAX_CALL_ID_BYTES)
    else {
        return out;
    };
    let index = match turn.step_by_call(call_id) {
        Some(index) => index,
        None if !turn.has_room_for_activity() => return out,
        None => {
            out.extend(close_stream(thread_id, turn, now_ms));
            let kind = tool_kind(update, call_id);
            let id = crate::ids::new_session_uuid();
            let index = turn.steps.len();
            turn.steps.push(Step {
                id,
                kind,
                started_at_ms: now_ms,
                completed_at_ms: None,
                tool_details: Some(Box::new(tool_details(update, cwd))),
            });
            out.push(wire::item_started(
                thread_id,
                &turn.id,
                wire::step_item(turn, index),
                now_ms,
            ));
            index
        }
    };
    let step = &mut turn.steps[index];
    if step.completed_at_ms.is_some() {
        return out;
    }
    let fresh = tool_details(update, cwd);
    if let Some(details) = &mut step.tool_details {
        if fresh.title.is_some() {
            details.title = fresh.title;
        }
        if !fresh.arguments.is_null() {
            details.arguments = fresh.arguments;
        }
        if fresh.output.is_some() {
            details.output = fresh.output;
        }
        if fresh.exit_code.is_some() {
            details.exit_code = fresh.exit_code;
        }
        if fresh.path.is_some() {
            details.path = fresh.path;
        }
        details.edit |= fresh.edit;
        details.added |= fresh.added;
    }
    let status = match update.get("status").and_then(Value::as_str) {
        Some("completed") => ToolStatus::Completed,
        Some("failed") => ToolStatus::Failed,
        _ => return out,
    };
    if let StepKind::Search {
        status: current, ..
    }
    | StepKind::Tool {
        status: current, ..
    } = &mut step.kind
    {
        *current = status;
    }
    step.completed_at_ms = Some(now_ms);
    out.push(wire::item_completed(
        thread_id,
        &turn.id,
        wire::step_item(turn, index),
        now_ms,
    ));
    out
}

fn tool_details(update: &Value, cwd: &std::path::Path) -> super::store::ToolDetails {
    let get = |key| update.get(key).and_then(Value::as_str);
    let limited = |value: &str, max| bounded_prefix(value, max).to_owned();
    let raw = update.get("rawInput").or_else(|| update.get("args"));
    let arguments = raw.map_or(Value::Null, |value| {
        let encoded = value.to_string();
        if encoded.len() <= 1024 {
            value.clone()
        } else {
            json!({"preview": limited(&encoded, 1000)})
        }
    });
    let content = update["content"].as_array();
    let diff = content.and_then(|items| items.iter().find(|item| item["type"] == "diff"));
    let text = update["rawOutput"]
        .as_str()
        .or_else(|| update["rawOutput"]["output"].as_str())
        .or_else(|| {
            content.and_then(|items| {
                items
                    .iter()
                    .find_map(|item| item.pointer("/content/text").and_then(Value::as_str))
            })
        });
    let output = if let Some(diff) = diff {
        let new = diff["newText"].as_str().unwrap_or_default();
        match diff["oldText"].as_str() {
            Some(old) => Some(format!(
                "- {}\n+ {}",
                limited(old, 1000),
                limited(new, 1000)
            )),
            None => Some(limited(new, 2048)),
        }
    } else {
        text.map(|value| limited(value, 2048)).or_else(|| {
            update
                .get("rawOutput")
                .filter(|output| !output.is_null() && **output != json!({}))
                .map(|output| limited(&output.to_string(), 2048))
        })
    };
    let path = diff
        .and_then(|item| item["path"].as_str())
        .or_else(|| update.pointer("/locations/0/path").and_then(Value::as_str))
        .or_else(|| {
            raw.and_then(|input| {
                input["Path"]
                    .as_str()
                    .or_else(|| input["TargetFile"].as_str())
            })
        });
    let command = (get("kind") == Some("execute") || get("name") == Some("run_command"))
        && raw.is_some_and(|input| input["CommandLine"].is_string());
    super::store::ToolDetails {
        title: get("title").map(|title| limited(title, 384)),
        arguments,
        output,
        cwd: command.then(|| limited(&cwd.to_string_lossy(), 1024)),
        path: path.map(|path| limited(path, 512)),
        edit: diff.is_some() || get("kind") == Some("edit"),
        added: diff.is_some_and(|diff| diff["oldText"].is_null()),
        exit_code: update["rawOutput"]["exit_code"].as_i64(),
    }
}

pub(super) fn close_all(thread_id: &str, turn: &mut TurnRecord, now_ms: i64) -> Vec<Value> {
    turn.close_steps(now_ms)
        .into_iter()
        .map(|index| {
            wire::item_completed(thread_id, &turn.id, wire::step_item(turn, index), now_ms)
        })
        .collect()
}

fn close_stream(thread_id: &str, turn: &mut TurnRecord, now_ms: i64) -> Option<Value> {
    let index = turn.close_stream(now_ms)?;
    Some(wire::item_completed(
        thread_id,
        &turn.id,
        wire::step_item(turn, index),
        now_ms,
    ))
}

fn start_step(
    thread_id: &str,
    turn: &mut TurnRecord,
    id: String,
    kind: StepKind,
    now_ms: i64,
) -> Value {
    turn.steps.push(Step {
        id,
        kind,
        tool_details: None,
        started_at_ms: now_ms,
        completed_at_ms: None,
    });
    let index = turn.steps.len() - 1;
    wire::item_started(thread_id, &turn.id, wire::step_item(turn, index), now_ms)
}

fn tool_kind(update: &Value, call_id: &str) -> StepKind {
    let label = |key: &str| {
        update
            .get(key)
            .and_then(Value::as_str)
            .filter(|value| is_label(value))
    };
    let name = label("name");
    if name == Some(wire::WEB_SEARCH_TOOL)
        && let Some(query) = update
            .get("title")
            .and_then(Value::as_str)
            .map(|title| single_line(title, MAX_SEARCH_QUERY_BYTES))
            .filter(|query| !query.is_empty())
    {
        return StepKind::Search {
            call_id: call_id.to_owned(),
            query,
            status: ToolStatus::InProgress,
        };
    }
    StepKind::Tool {
        call_id: call_id.to_owned(),
        tool: name.or_else(|| label("kind")).unwrap_or("tool").to_owned(),
        status: ToolStatus::InProgress,
        declined: false,
    }
}

fn is_label(value: &str) -> bool {
    let mut bytes = value.bytes();
    value.len() <= MAX_TOOL_LABEL_BYTES
        && bytes.next().is_some_and(|first| first.is_ascii_lowercase())
        && bytes.all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit() || byte == b'_')
}

fn single_line(text: &str, max_bytes: usize) -> String {
    let mut line = String::new();
    let words = text
        .split(|c: char| c.is_whitespace() || c.is_control())
        .filter(|word| !word.is_empty());
    for word in words {
        if !line.is_empty() {
            if line.len() == max_bytes {
                break;
            }
            line.push(' ');
        }
        let kept = bounded_prefix(word, max_bytes - line.len());
        line.push_str(kept);
        if kept.len() < word.len() {
            break;
        }
    }
    line
}

#[cfg(test)]
mod tests {
    use super::single_line;

    #[test]
    fn a_search_title_becomes_one_line_within_its_byte_cap() {
        assert_eq!(
            single_line("  \"Artemis II\"\n\tlaunch\u{7}date ", 64),
            "\"Artemis II\" launch date"
        );
        assert_eq!(single_line("ab cd", 4), "ab c");
        assert_eq!(single_line("é é", 3), "é ");
        assert_eq!(single_line("é é", 2), "é");
        assert_eq!(single_line("éé", 3), "é");
    }
}
