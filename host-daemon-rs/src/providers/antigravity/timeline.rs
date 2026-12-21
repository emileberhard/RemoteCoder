use crate::agents::tools::NAMESPACE;
use crate::providers::tool_items::single_hunk;
use crate::storage::tool_media::{ToolMediaStore, media_type_for_path};
use serde_json::{Map, Value, json};
use tracing::warn;

use super::store::{
    MAX_CALL_ID_BYTES, MAX_SEARCH_QUERY_BYTES, MAX_STEP_DETAILS_BYTES, MAX_THOUGHT_BYTES, Step,
    StepKind, ToolDetails, ToolProjection, ToolStatus, TurnRecord,
};
use super::{bounded_prefix, wire};

const MAX_TOOL_LABEL_BYTES: usize = 64;
const OFFLOADED_RESOURCE: &str = "[Resource offloaded to ";

pub(super) fn message_chunk(
    thread_id: &str,
    turn: &mut TurnRecord,
    text: &str,
    now_ms: i64,
) -> Vec<Value> {
    turn.hidden_thought_open = false;
    let mut out = Vec::new();
    let index = match turn.open_stream() {
        Some(step) if matches!(step.kind, StepKind::Message { .. }) => turn.steps.len() - 1,
        _ => {
            out.extend(close_stream(thread_id, turn, now_ms));
            let id = if turn.reply.is_empty() {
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
    if turn.hidden_steps.is_some() {
        let first = !std::mem::replace(&mut turn.hidden_thought_open, true);
        return hide_activity(thread_id, turn, u64::from(first), now_ms);
    }
    let room = MAX_THOUGHT_BYTES.saturating_sub(turn.thought_bytes());
    let kept = bounded_prefix(text, room);
    if kept.is_empty() {
        return Vec::new();
    }
    let mut out = Vec::new();
    let index = turn.steps.len().saturating_sub(1);
    let id = if let Some(step) = turn.open_stream()
        && matches!(step.kind, StepKind::Thought { .. })
    {
        let encoded_bytes = serde_json::to_vec(kept)
            .expect("serializable thought")
            .len()
            - 2;
        if !turn.activity_growth_fits(encoded_bytes) {
            turn.hidden_thought_open = true;
            return hide_activity(thread_id, turn, 1, now_ms);
        }
        turn.extend_thought(index, kept, encoded_bytes);
        turn.steps[index].id.clone()
    } else {
        let step = new_step(
            crate::ids::new_session_uuid(),
            StepKind::Thought {
                text: String::new(),
            },
            now_ms,
        );
        let encoded_bytes = serde_json::to_vec(kept)
            .expect("serializable thought")
            .len()
            - 2;
        if !turn.activity_fits_with_growth(&step, encoded_bytes) {
            turn.hidden_thought_open = true;
            return hide_activity(thread_id, turn, 1, now_ms);
        }
        out.extend(close_stream(thread_id, turn, now_ms));
        let id = step.id.clone();
        let index = turn.steps.len();
        turn.push_step(step);
        out.push(wire::item_started(
            thread_id,
            &turn.id,
            wire::step_item(turn, index),
            now_ms,
        ));
        turn.extend_thought(index, kept, encoded_bytes);
        id
    };
    out.push(wire::thought_delta(thread_id, &turn.id, &id, kept));
    out
}

pub(super) fn tool_update(
    thread_id: &str,
    cwd: &std::path::Path,
    turn: &mut TurnRecord,
    update: &Value,
    result: ToolResult,
    now_ms: i64,
) -> Vec<Value> {
    let Some(call_id) = update
        .get("toolCallId")
        .and_then(Value::as_str)
        .filter(|id| !id.is_empty() && id.len() <= MAX_CALL_ID_BYTES)
    else {
        return Vec::new();
    };
    turn.hidden_thought_open = false;
    let existing = turn.step_by_call(call_id);
    if turn.hidden_steps.is_some() && existing.is_none() {
        return hide_activity(
            thread_id,
            turn,
            u64::from(update["sessionUpdate"] == "tool_call"),
            now_ms,
        );
    }
    let mut fresh = tool_details(update, cwd, result);
    let mut out = Vec::new();
    let mut step = match existing {
        Some(index) if turn.steps[index].completed_at_ms.is_some() => return out,
        Some(index) => turn.steps[index].clone(),
        None => {
            let mut step = new_step(
                crate::ids::new_session_uuid(),
                tool_kind(update, call_id),
                now_ms,
            );
            let mut details = fresh.clone();
            if !matches!(details.projection, Some(ToolProjection::Mcp { .. })) {
                details.result = None;
            }
            bound_details(&mut details);
            step.tool_details = Some(Box::new(details));
            if !turn.activity_fits(&step, None) {
                return hide_activity(thread_id, turn, 1, now_ms);
            }
            out.extend(close_stream(thread_id, turn, now_ms));
            turn.push_step(step.clone());
            out.push(wire::item_started(
                thread_id,
                &turn.id,
                wire::step_item(turn, turn.steps.len() - 1),
                now_ms,
            ));
            step
        }
    };
    let index = existing.unwrap_or(turn.steps.len() - 1);
    if let StepKind::Tool { tool, .. } = &mut step.kind
        && let Some(name) = update["name"].as_str().filter(|name| is_label(name))
    {
        name.clone_into(tool);
    }
    if let StepKind::Search { query, .. } = &mut step.kind
        && let Some(title) = update["title"].as_str()
    {
        *query = single_line(title, MAX_SEARCH_QUERY_BYTES);
    }
    if let Some(details) = &mut step.tool_details {
        if fresh.title.is_some() {
            details.title = fresh.title;
        }
        if let Some(arguments) = fresh.arguments.as_object_mut() {
            if let Some(existing) = details.arguments.as_object_mut() {
                existing.append(arguments);
            } else {
                details.arguments = fresh.arguments;
            }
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
        if fresh.cwd.is_some() {
            details.cwd = fresh.cwd;
        }
        if update["content"]
            .as_array()
            .is_some_and(|items| items.iter().any(|item| item["type"] == "diff"))
        {
            details.diff = fresh.diff;
        }
        if fresh.process_id.is_some() {
            details.process_id = fresh.process_id;
        }
        let mcp = matches!(details.projection, Some(ToolProjection::Mcp { .. }));
        merge_result(details, fresh.result.filter(|_| mcp), fresh.media);
        details.edit |= fresh.edit;
        details.added |= fresh.added;
        bound_details(details);
    }
    let status = match update["status"].as_str() {
        Some("completed") => Some(ToolStatus::Completed),
        Some("failed") => Some(ToolStatus::Failed),
        _ => None,
    };
    if let Some(status) = status {
        finish_tool(&mut step, status, now_ms);
    }
    if turn.activity_fits(&step, Some(index)) {
        turn.replace_step(index, step);
    } else {
        if turn.hidden_steps.is_none() {
            out.extend(hide_activity(thread_id, turn, 0, now_ms));
        }
        if let Some(status) = status {
            let mut step = turn.steps[index].clone();
            finish_tool(&mut step, status, now_ms);
            turn.replace_step(index, step);
        }
    }
    if status.is_none() {
        return out;
    }
    out.push(wire::item_completed(
        thread_id,
        &turn.id,
        wire::step_item(turn, index),
        now_ms,
    ));
    out
}

fn finish_tool(step: &mut Step, status: ToolStatus, now_ms: i64) {
    step.close(now_ms);
    if let StepKind::Search {
        status: current, ..
    }
    | StepKind::Tool {
        status: current, ..
    } = &mut step.kind
    {
        *current = status;
    }
}

pub(super) fn compaction(
    thread_id: &str,
    turn: &mut TurnRecord,
    checkpoint: i64,
    now_ms: i64,
) -> Vec<Value> {
    turn.hidden_thought_open = false;
    if let Some(count) = &mut turn.compactions {
        *count += 1;
    }
    let id = format!("{}-checkpoint-{checkpoint}", turn.id);
    let mut step = new_step(id, StepKind::Compaction, now_ms);
    step.close(now_ms);
    if !turn.activity_fits(&step, None) {
        return hide_activity(thread_id, turn, 1, now_ms);
    }
    let mut out: Vec<_> = close_stream(thread_id, turn, now_ms).into_iter().collect();
    let index = turn.steps.len();
    turn.push_step(step);
    out.extend(completed_step(thread_id, turn, index, now_ms));
    out
}

fn completed_step(thread_id: &str, turn: &TurnRecord, index: usize, now_ms: i64) -> [Value; 2] {
    let item = wire::step_item(turn, index);
    [
        wire::item_started(thread_id, &turn.id, item.clone(), now_ms),
        wire::item_completed(thread_id, &turn.id, item, now_ms),
    ]
}

fn hide_activity(thread_id: &str, turn: &mut TurnRecord, count: u64, now_ms: i64) -> Vec<Value> {
    if let Some(hidden) = &mut turn.hidden_steps {
        *hidden = hidden.saturating_add(count);
        return Vec::new();
    }
    turn.hidden_steps = Some(count);
    let mut out: Vec<_> = close_stream(thread_id, turn, now_ms).into_iter().collect();
    let mut step = new_step(
        crate::ids::new_session_uuid(),
        StepKind::ActivityLimit,
        now_ms,
    );
    step.close(now_ms);
    turn.push_step(step);
    out.extend(completed_step(
        thread_id,
        turn,
        turn.steps.len() - 1,
        now_ms,
    ));
    out
}

pub(super) fn wrapped_mcp(name: &str, input: &Value) -> Option<ToolProjection> {
    if name != "call_mcp_tool" {
        return None;
    }
    let server = input["ServerName"].as_str()?;
    let tool = input["ToolName"].as_str()?;
    if !valid_mcp_label(server) || !valid_mcp_label(tool) {
        return None;
    }
    Some(ToolProjection::Mcp {
        server: server.into(),
        tool: tool.into(),
    })
}

pub(super) fn tool_input(update: &Value) -> (ToolProjection, Option<&Value>) {
    let name = update["name"].as_str().unwrap_or_default();
    let raw = update.get("rawInput").or_else(|| update.get("args"));
    if let Some(input) = raw
        && let Some(mcp) = wrapped_mcp(name, input)
    {
        return (mcp, input.get("Arguments"));
    }
    (projection(update, name), raw)
}

fn projection(update: &Value, name: &str) -> ToolProjection {
    if let Some((server, tool)) = mcp_name(name) {
        return ToolProjection::Mcp {
            server: server.into(),
            tool: tool.into(),
        };
    }
    match (update["kind"].as_str(), name) {
        (Some("execute"), _) | (_, "run_command") => ToolProjection::Command,
        (Some("edit"), _)
        | (_, "write_to_file" | "replace_file_content" | "multi_replace_file_content") => {
            ToolProjection::File
        }
        _ => ToolProjection::Dynamic,
    }
}

fn valid_mcp_label(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 256
        && name
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'_' | b'-' | b'.'))
}

pub(super) fn mcp_name(name: &str) -> Option<(&str, &str)> {
    if !valid_mcp_label(name) {
        return None;
    }
    if let Some(native) = name.strip_prefix("mcp__") {
        return native.split_once("__");
    }
    let rest = name.strip_prefix("mcp_")?;
    let (server, tool) = rest.split_once('_')?;
    (server == NAMESPACE).then_some((server, tool))
}

fn preview(value: &Value, bytes: usize) -> Value {
    if let Some(text) = value.as_str() {
        return json!(bounded_prefix(text, bytes));
    }
    let serialized = value.to_string();
    if serialized.len() <= bytes {
        value.clone()
    } else {
        json!({"preview": bounded_prefix(&serialized, bytes)})
    }
}

fn tool_details(update: &Value, cwd: &std::path::Path, result: ToolResult) -> ToolDetails {
    let get = |key| update.get(key).and_then(Value::as_str);
    let limited = |value: &str, max| bounded_prefix(value, max).to_owned();
    let (projection, raw) = tool_input(update);
    let raw_object = raw.and_then(Value::as_object);
    let mut arguments = Map::new();
    if let Some(raw) = raw_object {
        for key in [
            "CommandLine",
            "cwd",
            "Cwd",
            "Path",
            "TargetFile",
            "path",
            "title",
        ] {
            if let Some(value) = raw.get(key) {
                arguments.insert(
                    key.to_owned(),
                    preview(value, if key == "CommandLine" { 2048 } else { 512 }),
                );
            }
        }
        for (key, value) in raw.iter().take(24) {
            if key.len() <= 128 && !arguments.contains_key(key) {
                arguments.insert(key.clone(), preview(value, 512));
            }
        }
    }
    let content = update["content"].as_array();
    let diff = content.and_then(|items| items.iter().find(|item| item["type"] == "diff"));
    let raw_out = &update["rawOutput"];
    let text = raw_out
        .as_str()
        .or_else(|| raw_out["output"].as_str())
        .or_else(|| raw_out["Output"].as_str())
        .or_else(|| {
            content.and_then(|items| {
                items
                    .iter()
                    .find_map(|item| item.pointer("/content/text").and_then(Value::as_str))
            })
        });
    let output = text.map(|value| limited(value, 2048)).or_else(|| {
        (!raw_out.is_null() && raw_out.as_object().is_none_or(|object| !object.is_empty()))
            .then(|| limited(&raw_out.to_string(), 2048))
    });
    let path = diff
        .and_then(|item| item["path"].as_str())
        .or_else(|| update.pointer("/locations/0/path").and_then(Value::as_str))
        .or_else(|| {
            raw.and_then(|input| {
                ["Path", "TargetFile", "path"]
                    .iter()
                    .find_map(|key| input[*key].as_str())
            })
        })
        .map(|path| limited(path, 512));
    let added = diff.is_some_and(|diff| diff["oldText"].is_null());
    let patch = diff.and_then(|diff| {
        let new = diff["newText"].as_str()?;
        match diff["oldText"].as_str() {
            Some(old) => single_hunk(old, new),
            None => Some(new.to_owned()),
        }
    });
    let command = matches!(projection, ToolProjection::Command);
    let explicit_cwd = raw
        .and_then(|input| ["cwd", "Cwd"].iter().find_map(|key| input[*key].as_str()))
        .or_else(|| get("cwd"));
    let process_id = ["processId", "ProcessId", "pid"]
        .iter()
        .find_map(|key| update.get(key).or_else(|| raw_out.get(key)))
        .and_then(|id| {
            id.as_str()
                .map(|id| limited(id, 128))
                .or_else(|| id.as_u64().map(|id| id.to_string()))
        });
    ToolDetails {
        projection: Some(projection),
        title: get("title").map(|title| limited(title, 384)),
        arguments: if arguments.is_empty() {
            Value::Null
        } else {
            Value::Object(arguments)
        },
        output,
        cwd: explicit_cwd
            .map(|cwd| limited(cwd, 1024))
            .or_else(|| command.then(|| limited(&cwd.to_string_lossy(), 1024))),
        path,
        edit: diff.is_some() || get("kind") == Some("edit"),
        added,
        exit_code: raw_out["exit_code"]
            .as_i64()
            .or_else(|| raw_out["ExitCode"].as_i64()),
        process_id,
        result: result.result,
        media: result.media,
        diff: patch,
    }
}

fn bound_details(details: &mut ToolDetails) {
    let fits = |details: &ToolDetails| {
        serde_json::to_vec(details).is_ok_and(|bytes| bytes.len() <= MAX_STEP_DETAILS_BYTES)
    };
    if fits(details) {
        return;
    }
    details.output = details
        .output
        .as_deref()
        .map(|text| bounded_prefix(text, 640).into());
    if let Some(arguments) = details.arguments.as_object_mut() {
        arguments.retain(|key, _| {
            matches!(
                key.as_str(),
                "CommandLine" | "cwd" | "Cwd" | "path" | "Path" | "TargetFile" | "title"
            )
        });
        for value in arguments.values_mut() {
            *value = preview(value, 512);
        }
    }
    if !fits(details) {
        details.output = None;
        details.diff = None;
        if let Some(result) = &mut details.result {
            result["structuredContent"] = Value::Null;
            if let Some(content) = result["content"].as_array_mut() {
                content.truncate(1);
                for entry in content {
                    if let Some(text) = entry["text"].as_str() {
                        entry["text"] = json!(bounded_prefix(text, 384));
                    }
                }
            }
        }
    }
    if !fits(details) {
        details.arguments = details
            .arguments
            .as_object()
            .map(|args| {
                Value::Object(
                    args.iter()
                        .map(|(key, value)| (key.clone(), preview(value, 128)))
                        .collect(),
                )
            })
            .unwrap_or(Value::Null);
        details.cwd = details
            .cwd
            .as_deref()
            .map(|cwd| bounded_prefix(cwd, 384).into());
        details.path = details
            .path
            .as_deref()
            .map(|path| bounded_prefix(path, 384).into());
    }
    if !fits(details) {
        details.result = None;
        details.arguments = Value::Null;
    }
    if !fits(details) {
        details.media = None;
    }
}

#[derive(Default)]
pub(super) struct ToolResult {
    result: Option<Value>,
    media: Option<Value>,
}

impl ToolResult {
    pub(super) fn add_media(&mut self, media: Vec<Value>) {
        if !media.is_empty() {
            merge_unique(
                self.media.get_or_insert_with(|| json!([])),
                Value::Array(media),
            );
        }
    }
}

pub(super) async fn seen_images(update: &Value, store: Option<&ToolMediaStore>) -> Vec<Value> {
    let read = update["name"] == wire::READ_FILE_TOOL;
    let mut media = Vec::new();
    if !read
        && matches!(
            tool_input(update).0,
            ToolProjection::Dynamic | ToolProjection::Mcp { .. }
        )
    {
        let raw = &update["rawOutput"];
        let texts = [raw, &raw["output"], &raw["Output"]]
            .into_iter()
            .filter_map(Value::as_str)
            .chain(
                update["content"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter_map(|entry| entry.pointer("/content/text").and_then(Value::as_str)),
            );
        for text in texts {
            for (at, _) in text.match_indices(OFFLOADED_RESOURCE) {
                let Some(path) = text[at + OFFLOADED_RESOURCE.len()..]
                    .split_once(']')
                    .and_then(|(url, _)| url::Url::parse(url).ok())
                    .and_then(|url| url.to_file_path().ok())
                    .and_then(|path| path.to_str().map(str::to_owned))
                else {
                    continue;
                };
                if let Some(mime_type) = image_type(&path) {
                    media.push(json!({"path": path, "mimeType": mime_type}));
                }
            }
        }
    }
    let source = ["/locations/0/path", "/rawInput/Path", "/rawInput/path"]
        .iter()
        .find_map(|pointer| update.pointer(pointer).and_then(Value::as_str))
        .filter(|path| std::path::Path::new(path).is_absolute());
    if read
        && update["status"] == "completed"
        && let Some(store) = store
        && let Some(source) = source
        && let Some(mime_type) = image_type(source)
    {
        match store.keep_copy(std::path::Path::new(source)).await {
            Ok(Some(path)) => media.push(json!({"path": path, "mimeType": mime_type})),
            Ok(None) => {}
            Err(error) => {
                warn!(error = %format!("{error:#}"), "failed to keep a viewed image for clients");
            }
        }
    }
    media
}

pub(super) fn image_type(path: &str) -> Option<&'static str> {
    media_type_for_path(path).filter(|mime_type| mime_type.starts_with("image/"))
}

pub(super) async fn take_mcp_result(
    update: &mut Value,
    media: Option<&ToolMediaStore>,
    server: &str,
    tool: &str,
) -> ToolResult {
    let output = &update["rawOutput"];
    let parsed = output
        .as_str()
        .filter(|text| text.starts_with('{'))
        .and_then(|text| serde_json::from_str::<Value>(text).ok());
    let nested = parsed.as_ref().unwrap_or(output);
    let candidates = [
        nested,
        &nested["result"],
        &nested["output"],
        &nested["Output"],
    ];
    let result = candidates
        .into_iter()
        .find(|item| item["content"].is_array() || item["structuredContent"].is_object());
    let mut blocks = Vec::new();
    if let Some(content) = result.and_then(|result| result["content"].as_array()) {
        blocks.extend(content.iter().filter_map(result_block).take(8));
    }
    if let Some(content) = update["content"].as_array() {
        let wrapped = content
            .iter()
            .filter_map(|entry| result_block(&entry["content"]))
            .take(8);
        for entry in wrapped {
            if blocks.len() >= 8 {
                break;
            }
            if !blocks.contains(&entry) {
                blocks.push(entry);
            }
        }
    }
    let structured = result
        .and_then(|result| result.get("structuredContent"))
        .filter(|value| value.is_object())
        .map(|value| preview(value, 2048));
    if blocks.is_empty() && structured.is_none() {
        return ToolResult::default();
    }
    if result.is_some() {
        update["rawOutput"] = Value::Null;
    }
    let mut item = json!({
        "type": "mcpToolCall", "server": server, "tool": tool,
        "result": {"content": blocks, "structuredContent": structured},
    });
    let _ = crate::wire::tool_media::compact_tool_media(&mut item, media).await;
    ToolResult {
        result: item.get_mut("result").map(Value::take),
        media: item.get_mut("rcMedia").map(Value::take),
    }
}

fn result_block(entry: &Value) -> Option<Value> {
    match entry["type"].as_str()? {
        "text" => {
            Some(json!({"type": "text", "text": bounded_prefix(entry["text"].as_str()?, 2048)}))
        }
        "image" => Some(
            json!({"type": "image", "mimeType": entry["mimeType"].as_str()?,
            "data": entry["data"].as_str()?}),
        ),
        _ => None,
    }
}

fn merge_result(details: &mut ToolDetails, result: Option<Value>, media: Option<Value>) {
    if let Some(mut result) = result {
        if let Some(existing) = &mut details.result {
            merge_unique(&mut existing["content"], result["content"].take());
            if !result["structuredContent"].is_null() {
                existing["structuredContent"] = result["structuredContent"].take();
            }
        } else {
            details.result = Some(result);
        }
    }
    if let Some(media) = media {
        merge_unique(details.media.get_or_insert_with(|| json!([])), media);
    }
}

fn merge_unique(existing: &mut Value, fresh: Value) {
    if let (Some(existing), Value::Array(fresh)) = (existing.as_array_mut(), fresh) {
        for value in fresh {
            if existing.len() < 8 && !existing.contains(&value) {
                existing.push(value);
            }
        }
    }
}

pub(super) fn steer(thread_id: &str, turn: &mut TurnRecord, step: Step, now_ms: i64) -> Vec<Value> {
    let n = turn.steps.len();
    let mut out: Vec<_> = close_stream(thread_id, turn, now_ms).into_iter().collect();
    turn.push_step(step);
    out.push(wire::item_started(
        thread_id,
        &turn.id,
        wire::step_item(turn, n),
        now_ms,
    ));
    turn.close_step(n, now_ms);
    out.push(wire::item_completed(
        thread_id,
        &turn.id,
        wire::step_item(turn, n),
        now_ms,
    ));
    out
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
    turn.push_step(new_step(id, kind, now_ms));
    let index = turn.steps.len() - 1;
    wire::item_started(thread_id, &turn.id, wire::step_item(turn, index), now_ms)
}

pub(super) fn new_step(id: String, kind: StepKind, now_ms: i64) -> Step {
    Step {
        id,
        kind,
        tool_details: None,
        started_at_ms: now_ms,
        completed_at_ms: None,
    }
}

fn tool_kind(update: &Value, call_id: &str) -> StepKind {
    let label = |key: &str| {
        update
            .get(key)
            .and_then(Value::as_str)
            .filter(|value| is_label(value))
    };
    let name = label("name");
    if name == Some(wire::WEB_SEARCH_TOOL) {
        let query = update["title"]
            .as_str()
            .map(|title| single_line(title, MAX_SEARCH_QUERY_BYTES))
            .unwrap_or_default();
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
    use super::super::store::TurnStatus;
    use super::*;
    use std::path::Path;

    fn scratch_turn() -> TurnRecord {
        TurnRecord {
            kind: super::super::store::TurnKind::User,
            id: "turn".into(),
            user_item_id: "user".into(),
            agent_item_id: "agent".into(),
            client_id: None,
            input: "probe".into(),
            dictation_model_text: None,
            dictation_delivery: Vec::new(),
            dictation_fingerprint: None,
            image_count: 0,
            reply: String::new(),
            status: TurnStatus::InProgress,
            error: None,
            started_at_ms: 0,
            completed_at_ms: None,
            steps: vec![],
            hidden_steps: None,
            compactions: None,
            inspection: Default::default(),
            step_usage: Default::default(),
            hidden_thought_open: false,
            restart: None,
            launch: None,
            inference_route: None,
            applied_effort: None,
            serving_provider: None,
            failure_class: None,
            selection: None,
        }
    }

    #[test]
    fn gemini_edits_publish_a_complete_patch_or_no_patch_at_all() {
        let mut turn = scratch_turn();
        for (id, old, new, expected) in [
            ("add", None, "new file\n".to_owned(), Some("new file\n")),
            (
                "edit",
                Some("before\n"),
                "after\n".to_owned(),
                Some("@@ -1,1 +1,1 @@\n-before\n+after\n"),
            ),
            ("oversize", None, "a".repeat(MAX_STEP_DETAILS_BYTES), None),
        ] {
            let frame =
                json!({"toolCallId":id,"kind":"edit","locations":[{"path":"/workspace/file"}]});
            let events = tool_update(
                "thread",
                Path::new("/workspace"),
                &mut turn,
                &frame,
                ToolResult::default(),
                1,
            );
            let item = &events[0]["params"]["item"];
            assert_eq!(item["type"], "fileChange");
            let frame = json!({"toolCallId":id,"status":"completed","content":[
                {"type":"diff","path":"/workspace/file","oldText":old,"newText":new}
            ]});
            let events = tool_update(
                "thread",
                Path::new("/workspace"),
                &mut turn,
                &frame,
                ToolResult::default(),
                2,
            );
            let ended = &events.last().unwrap()["params"]["item"];
            assert_eq!(ended["id"], item["id"]);
            assert_eq!(ended["changes"][0]["diff"].as_str(), expected);
        }
    }

    #[test]
    fn step_budget_keeps_one_notice_counts_hidden_steps_and_preserves_reply() {
        let mut turn = scratch_turn();
        let data = "z".repeat(512);
        let mut args = serde_json::Map::new();
        for index in 0..10 {
            args.insert(format!("arg{index}"), json!(data));
        }
        let count = 1500;
        for index in 0..count {
            let frame = json!({
                "sessionUpdate":"tool_call", "toolCallId":format!("call-{index}"),
                "name":"lookup", "rawInput":args, "rawOutput":"x".repeat(2048), "status":"completed",
            });
            tool_update(
                "thread",
                Path::new("/"),
                &mut turn,
                &frame,
                ToolResult::default(),
                1,
            );
            let mut update = frame;
            update["sessionUpdate"] = json!("tool_call_update");
            tool_update(
                "thread",
                Path::new("/"),
                &mut turn,
                &update,
                ToolResult::default(),
                2,
            );
        }
        let shown = turn
            .steps
            .iter()
            .filter(|step| matches!(step.kind, StepKind::Tool { .. }))
            .count();
        assert!(shown > 512 && shown < count);
        assert_eq!(turn.hidden_steps, Some((count - shown) as u64));
        assert_eq!(
            turn.steps
                .iter()
                .filter(|step| matches!(step.kind, StepKind::ActivityLimit))
                .count(),
            1
        );
        message_chunk("thread", &mut turn, "Still flowing", 3);
        message_chunk("thread", &mut turn, " after the notice.", 4);
        close_all("thread", &mut turn, 5);
        let encoded = serde_json::to_value(&turn).unwrap();
        assert!(
            serde_json::to_vec(&encoded["steps"]).unwrap().len()
                <= super::super::store::STEP_BUDGET_BYTES
        );
        let stored: TurnRecord = serde_json::from_value(encoded).unwrap();
        let items = wire::turn_items(&stored);
        assert_eq!(
            items[items.len() - 2]["tool"],
            "Later activity in this turn is not shown"
        );
        assert_eq!(
            items.last().unwrap()["text"],
            "Still flowing after the notice."
        );
    }

    #[test]
    fn command_and_late_fields_merge_without_changing_the_started_item_kind() {
        let mut turn = scratch_turn();
        let cwd = Path::new("/workspace");
        let mut send =
            |update| tool_update("thread", cwd, &mut turn, &update, ToolResult::default(), 1);
        let start =
            send(json!({"toolCallId":"command", "kind":"execute", "title":"Running shell"}));
        let id = &start[0]["params"]["item"]["id"];
        assert_eq!(start[0]["params"]["item"]["type"], "commandExecution");
        send(
            json!({"toolCallId":"command", "rawInput":{"CommandLine":"pwd", "payload":"x".repeat(9000)}}),
        );
        let end = send(json!({"toolCallId":"command", "name":"run_command",
            "rawInput":{"cwd":"/alternate"}, "rawOutput":{"output":"done","exit_code":0, "ProcessId":42},
            "status":"completed"}));
        let item = &end[0]["params"]["item"];
        assert_eq!(item["id"], *id);
        assert_eq!(item["type"], "commandExecution");
        assert_eq!(item["command"], "pwd");
        assert_eq!(item["cwd"], "/alternate");
        assert_eq!(item["processId"], "42");
        assert_eq!(item["aggregatedOutput"], "done");

        let start = send(json!({"toolCallId":"late", "kind":"other"}));
        let end = send(
            json!({"toolCallId":"late", "kind":"edit", "name":"write_to_file",
            "rawInput":{"TargetFile":"/workspace/late.txt"}, "status":"completed"}),
        );
        let first = &start[0]["params"]["item"];
        let last = &end[0]["params"]["item"];
        assert_eq!(first["id"], last["id"]);
        assert_eq!(last["type"], "dynamicToolCall");
        assert_eq!(last["tool"], "write_to_file");
        assert_eq!(last["arguments"]["TargetFile"], "/workspace/late.txt");
    }

    #[tokio::test]
    async fn wrapped_visual_keeps_its_title_and_marker_across_updates_and_replay() {
        let mut turn = scratch_turn();
        let cwd = Path::new("/workspace");
        let start = json!({"toolCallId":"v", "kind":"execute", "name":"call_mcp_tool",
            "title":"MCP Tool publish_visual", "rawInput":{"ServerName":"remotecoder",
            "ToolName":"publish_visual","Arguments":{"html":"x".repeat(9000),"title":"Plot"}}});
        let frames = tool_update("thread", cwd, &mut turn, &start, ToolResult::default(), 1);
        let first = &frames[0]["params"]["item"];
        assert_eq!(first["type"], "mcpToolCall");
        let marker = format!("![Plot](rc-visual:{})", "a".repeat(64));
        let end = json!({"toolCallId":"v", "status":"completed",
            "rawOutput":format!("Reply marker:\n{marker}\n")});
        let mut frames = tool_update("thread", cwd, &mut turn, &end, ToolResult::default(), 2);
        crate::wire::tool_media::compact_tool_media(&mut frames[0], None)
            .await
            .unwrap();
        let item = &frames[0]["params"]["item"];
        assert_eq!(item["id"], first["id"]);
        assert_eq!(item["rcVisual"]["marker"], marker);
        let stored: TurnRecord =
            serde_json::from_slice(&serde_json::to_vec(&turn).unwrap()).unwrap();
        let mut replay = wire::step_item(&stored, 0);
        crate::wire::tool_media::compact_tool_media(&mut replay, None)
            .await
            .unwrap();
        assert_eq!(&replay, item);
    }

    #[tokio::test]
    async fn compact_mcp_media_and_structured_result_survive_record_serialization() {
        let root = tempfile::tempdir().unwrap();
        let store = ToolMediaStore::new(root.path().to_owned());
        let mut turn = scratch_turn();
        let mut update = json!({"toolCallId":"photo", "name":format!("mcp_{NAMESPACE}_take_photo"),
            "status":"completed", "rawOutput":{"structuredContent":{"camera":"front"},
            "content":[{"type":"image","mimeType":"image/png","data":"AA=="}]}});
        let mcp_result = take_mcp_result(&mut update, Some(&store), NAMESPACE, "take_photo").await;
        let output = tool_update("thread", root.path(), &mut turn, &update, mcp_result, 1);
        let completed = &output[1]["params"]["item"];
        let path = completed["rcMedia"][0]["path"].as_str().unwrap();
        assert_eq!(std::fs::read(path).unwrap(), [0]);
        assert_eq!(completed["result"]["structuredContent"]["camera"], "front");
        assert_eq!(completed["result"]["content"][0]["data"], "");
        let bytes = serde_json::to_vec(&turn).unwrap();
        let reopened: TurnRecord = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(&wire::step_item(&reopened, 0), completed);
    }

    #[tokio::test]
    async fn a_read_image_completes_as_an_image_view_with_a_stored_copy() {
        let root = tempfile::tempdir().unwrap();
        let store = ToolMediaStore::new(root.path().to_owned());
        let source = root.path().join("IMG_7742.jpeg");
        std::fs::write(&source, b"jpeg").unwrap();
        let path = source.to_str().unwrap();
        let mut turn = scratch_turn();
        let started = json!({"toolCallId":"read", "name":"read_file", "kind":"read",
            "status":"in_progress", "locations":[{"path":path}], "rawInput":{"Path":path}});
        let start = tool_update(
            "thread",
            root.path(),
            &mut turn,
            &started,
            ToolResult::default(),
            1,
        );
        assert_eq!(start[0]["params"]["item"]["type"], "dynamicToolCall");
        let mut done = started.clone();
        done["status"] = json!("completed");
        done["rawOutput"] = json!("Showing binary file of type image/jpeg");
        let mut result = ToolResult::default();
        result.add_media(seen_images(&done, Some(&store)).await);
        let output = tool_update("thread", root.path(), &mut turn, &done, result, 2);
        let item = &output[0]["params"]["item"];
        assert_eq!(item["type"], "imageView");
        assert_eq!(item["path"], path);
        assert_eq!(item["rcMedia"][0]["mimeType"], "image/jpeg");
        let kept = item["rcMedia"][0]["path"].as_str().unwrap();
        assert_ne!(kept, path);
        assert_eq!(std::fs::read(kept).unwrap(), b"jpeg");
        let reopened: TurnRecord =
            serde_json::from_slice(&serde_json::to_vec(&turn).unwrap()).unwrap();
        assert_eq!(&wire::step_item(&reopened, 0), item);
    }

    #[tokio::test]
    async fn images_agy_offloads_from_a_tool_result_reach_clients() {
        let root = tempfile::tempdir().unwrap();
        let image = root.path().join("brain/steps/6/media_0.png");
        let text = format!(
            "Here is the swatch.\n[Resource offloaded to file://{}]",
            image.display()
        );
        let update = json!({"toolCallId":"swatch", "name":"mcp_probe_swatch", "kind":"other",
            "status":"completed", "rawOutput":text,
            "content":[{"type":"content", "content":{"type":"text", "text":text}}]});
        let mut result = ToolResult::default();
        result.add_media(seen_images(&update, None).await);
        let mut turn = scratch_turn();
        let output = tool_update("thread", root.path(), &mut turn, &update, result, 1);
        let item = &output[1]["params"]["item"];
        assert_eq!(item["type"], "dynamicToolCall");
        for name in ["read_file", "run_command"] {
            let mut quoted = update.clone();
            quoted["name"] = json!(name);
            assert!(
                seen_images(&quoted, None).await.is_empty(),
                "{name} output only quotes a marker"
            );
        }
        assert_eq!(
            item["rcMedia"],
            json!([{"path": image, "mimeType": "image/png"}])
        );
    }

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
