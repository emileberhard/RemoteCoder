use super::{
    MAX_PENDING_TOOL_BYTES, MAX_PENDING_TOOLS, MAX_PROVIDER_ID_BYTES, Translated, TurnTranslator,
};
use crate::providers::claude::capacity::CapacityExceeded;
use crate::providers::tool_items::{self, CommandExecution, McpCall};
use serde_json::{Map, Value, json};

#[derive(Debug, Clone)]
pub(super) struct PendingTool {
    pub(super) tool_name: String,
    pub(super) input: Value,
    pub(super) started_at_ms: i64,
    pub(super) bytes: usize,
}

impl TurnTranslator {
    pub(super) fn start_tool_item(&mut self, block: &Value, out: &mut Translated) {
        let Some(tool_use_id) = block.get("id").and_then(Value::as_str) else {
            return;
        };
        if tool_use_id.len() > MAX_PROVIDER_ID_BYTES {
            out.capacity_error = Some(CapacityExceeded {
                resource: "provider identifier bytes",
                limit: MAX_PROVIDER_ID_BYTES,
            });
            return;
        }
        let name = block
            .get("name")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_string();
        let mut input = block.get("input").cloned().unwrap_or_else(|| json!({}));
        crate::agents::mcp::remove_notification_permit(&mut input);
        let started_at_ms = crate::time::unix_millis();

        // TodoWrite is a plan update, not a timeline item.
        if name == "TodoWrite" {
            if let Some(plan) = plan_notification(&input) {
                out.notifications.push(json!({
                    "method": "turn/plan/updated",
                    "params": {
                        "threadId": self.thread_id,
                        "turnId": self.turn_id,
                        "explanation": Value::Null,
                        "plan": plan,
                    }
                }));
            }
            return;
        }

        let previous_bytes = self
            .pending_tools
            .get(tool_use_id)
            .map_or(0, |tool| tool.bytes);
        if previous_bytes == 0 && self.pending_tools.len() >= MAX_PENDING_TOOLS {
            out.capacity_error = Some(CapacityExceeded {
                resource: "pending tools",
                limit: MAX_PENDING_TOOLS,
            });
            return;
        }
        let encoded = match crate::wire::json::encoded_len(&input) {
            Ok(bytes) => bytes,
            Err(_) => {
                out.capacity_error = Some(CapacityExceeded {
                    resource: "pending tool bytes",
                    limit: MAX_PENDING_TOOL_BYTES,
                });
                return;
            }
        };
        let bytes = encoded
            .saturating_mul(4)
            .saturating_add(name.len())
            .saturating_add(tool_use_id.len())
            .saturating_add(256);
        if bytes > MAX_PENDING_TOOL_BYTES.saturating_sub(self.pending_tool_bytes - previous_bytes) {
            out.capacity_error = Some(CapacityExceeded {
                resource: "pending tool bytes",
                limit: MAX_PENDING_TOOL_BYTES,
            });
            return;
        }
        self.pending_tool_bytes = self.pending_tool_bytes - previous_bytes + bytes;
        self.pending_tools.insert(
            tool_use_id.to_string(),
            PendingTool {
                tool_name: name.clone(),
                input: input.clone(),
                started_at_ms,
                bytes,
            },
        );

        let item = tool_item(
            tool_use_id,
            &name,
            &input,
            &self.cwd,
            ToolOutcome::InProgress,
        );
        out.notifications.push(self.item_started(item));
    }

    pub(super) fn complete_tool_item(
        &mut self,
        result: &Value,
        tool_use_result: Option<&Value>,
        out: &mut Translated,
    ) {
        let Some(tool_use_id) = result.get("tool_use_id").and_then(Value::as_str) else {
            return;
        };
        let Some(pending) = self.pending_tools.shift_remove(tool_use_id) else {
            return;
        };
        self.pending_tool_bytes -= pending.bytes;
        let duration_ms = Some((crate::time::unix_millis() - pending.started_at_ms).max(0));
        let item = tool_item(
            tool_use_id,
            &pending.tool_name,
            &pending.input,
            &self.cwd,
            ToolOutcome::finished(result, tool_use_result.cloned(), duration_ms),
        );
        out.notifications.push(self.item_completed(item));
    }
}

pub(crate) fn is_advisor_call(block: &Value) -> bool {
    block.get("type").and_then(Value::as_str) == Some("server_tool_use")
        && block.get("name").and_then(Value::as_str) == Some("advisor")
}

pub(crate) enum ToolOutcome {
    InProgress,
    Finished {
        is_error: bool,
        result_text: Option<String>,
        tool_use_result: Option<Value>,
        images: Vec<Value>,
        duration_ms: Option<i64>,
    },
}

impl ToolOutcome {
    pub(crate) fn finished(
        result: &Value,
        tool_use_result: Option<Value>,
        duration_ms: Option<i64>,
    ) -> Self {
        if result.get("type").and_then(Value::as_str) == Some("advisor_tool_result") {
            let content = result.get("content");
            let is_error = content
                .and_then(|content| content.get("type"))
                .and_then(Value::as_str)
                == Some("advisor_tool_result_error");
            let text_field = if is_error { "error_code" } else { "text" };
            return ToolOutcome::Finished {
                is_error,
                result_text: content
                    .and_then(|content| content.get(text_field))
                    .and_then(Value::as_str)
                    .map(str::to_owned),
                tool_use_result: None,
                images: Vec::new(),
                duration_ms,
            };
        }
        ToolOutcome::Finished {
            is_error: result
                .get("is_error")
                .and_then(Value::as_bool)
                .unwrap_or(false),
            result_text: tool_result_text(result),
            images: tool_result_images(result),
            tool_use_result,
            duration_ms,
        }
    }

    fn status(&self) -> &'static str {
        match self {
            ToolOutcome::InProgress => "inProgress",
            ToolOutcome::Finished { is_error: true, .. } => "failed",
            ToolOutcome::Finished { .. } => "completed",
        }
    }

    fn duration_ms(&self) -> Option<i64> {
        match self {
            ToolOutcome::InProgress => None,
            ToolOutcome::Finished { duration_ms, .. } => *duration_ms,
        }
    }

    fn is_error(&self) -> bool {
        matches!(self, ToolOutcome::Finished { is_error: true, .. })
    }

    fn images(&self) -> &[Value] {
        match self {
            ToolOutcome::InProgress => &[],
            ToolOutcome::Finished { images, .. } => images,
        }
    }
}

/// Maps a Claude tool call onto the closest native app item type.
pub(crate) fn tool_item(
    tool_use_id: &str,
    tool_name: &str,
    input: &Value,
    cwd: &str,
    outcome: ToolOutcome,
) -> Value {
    if let Some(rest) = tool_name.strip_prefix("mcp__") {
        let mut parts = rest.splitn(2, "__");
        let server = parts.next().unwrap_or_default().to_string();
        let tool = parts.next().unwrap_or_default().to_string();
        return mcp_tool_call_item(tool_use_id, &server, &tool, input, &outcome);
    }

    match tool_name {
        "Bash" => command_execution_item(tool_use_id, input, cwd, &outcome),
        "Edit" | "Write" | "NotebookEdit" => {
            file_change_item(tool_use_id, tool_name, input, &outcome)
        }
        "WebSearch" => web_search_item(tool_use_id, input),
        "Read" => read_item(tool_use_id, input, &outcome),
        _ => dynamic_tool_call_item(tool_use_id, tool_name, input, &outcome, outcome.images()),
    }
}

fn read_item(tool_use_id: &str, input: &Value, outcome: &ToolOutcome) -> Value {
    let result = match outcome {
        ToolOutcome::Finished {
            is_error: false,
            tool_use_result: Some(result),
            ..
        } => Some(result),
        _ => None,
    };
    let path = result
        .and_then(|result| result.pointer("/file/filePath"))
        .or_else(|| input.get("file_path"))
        .and_then(Value::as_str)
        .filter(|path| std::path::Path::new(path).is_absolute());
    let kind = result
        .and_then(|result| result.get("type"))
        .and_then(Value::as_str);
    match (kind, path) {
        (Some("image"), Some(path)) => {
            let mut item = json!({ "type": "imageView", "id": tool_use_id, "path": path });
            if let Some(image) = outcome.images().first() {
                item["imageUrl"] = json!(data_url(image));
            }
            item
        }
        (Some("pdf" | "parts"), Some(path)) => {
            let name = std::path::Path::new(path)
                .file_name()
                .map(|name| name.to_string_lossy());
            let mut item = dynamic_tool_call_item(tool_use_id, "Read", input, outcome, &[]);
            item["rcMedia"] =
                json!([{ "path": path, "mimeType": "application/pdf", "name": name }]);
            item
        }
        _ => dynamic_tool_call_item(tool_use_id, "Read", input, outcome, outcome.images()),
    }
}

fn command_execution_item(
    tool_use_id: &str,
    input: &Value,
    cwd: &str,
    outcome: &ToolOutcome,
) -> Value {
    let output = match outcome {
        ToolOutcome::Finished {
            tool_use_result,
            result_text,
            ..
        } => tool_use_result
            .as_ref()
            .and_then(aggregated_shell_output)
            .or_else(|| result_text.clone()),
        _ => None,
    };
    let mut item = CommandExecution {
        id: tool_use_id,
        command: input["command"].as_str().unwrap_or_default(),
        cwd,
        process_id: None,
        status: outcome.status(),
        output: output.as_deref(),
        exit_code: None,
        duration_ms: outcome.duration_ms(),
    }
    .item();
    if let ToolOutcome::Finished {
        tool_use_result: Some(result),
        ..
    } = outcome
        && let Some(diff) = result.get("bashEditDiff")
        && let Some(edits) = bash_edits(diff)
    {
        item["rcBashEdits"] = edits;
    }
    item
}

fn bash_edits(diff: &Value) -> Option<Value> {
    let files = diff["files"]
        .as_array()
        .map(Vec::as_slice)
        .unwrap_or_default();
    let paths = diff["changedFiles"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(Value::as_str);
    let mut incomplete = diff["unavailable"] == true || diff["moreFiles"].as_u64().unwrap_or(0) > 0;
    let mut seen = std::collections::HashSet::new();
    let mut changes = Vec::new();
    let mut remaining = 256 * 1024usize;
    for (path, file) in files
        .iter()
        .filter_map(|file| Some((file["filePath"].as_str()?, file)))
        .chain(paths.map(|path| (path, &Value::Null)))
    {
        if path.is_empty() || !seen.insert(path) {
            continue;
        }
        if changes.len() >= 128 {
            incomplete = true;
            break;
        }
        let listed = |name: &str| {
            diff[name]
                .as_array()
                .is_some_and(|paths| paths.iter().any(|p| p == path))
        };
        let kind = if file["created"] == true || listed("createdFiles") {
            "add"
        } else if file["deleted"] == true || listed("deletedFiles") {
            "delete"
        } else {
            "update"
        };
        let mut body = None;
        if diff["screened"] != true
            && file["screened"] != true
            && diff["unavailable"] != true
            && let Some(hunks) = file["hunks"].as_array().filter(|h| !h.is_empty())
        {
            body = if kind == "update" {
                structured_patch(hunks)
            } else {
                let marker = if kind == "add" { '+' } else { '-' };
                hunks.iter().try_fold(String::new(), |mut text, h| {
                    for line in h["lines"].as_array()? {
                        if line.as_str()? == "\\ No newline at end of file" {
                            text.pop();
                            continue;
                        }
                        text.push_str(line.as_str()?.strip_prefix(marker)?);
                        text.push('\n');
                    }
                    Some(text)
                })
            };
        }
        if let Some(text) = &body {
            if text.len() > remaining {
                body = None;
                incomplete = true
            } else {
                remaining -= text.len()
            }
        }
        changes.push(json!({"path":path,"kind":{"type":kind},"diff":body,"rcOrigin":"bash"}));
    }
    (!changes.is_empty() || incomplete).then(|| json!({"changes":changes,"incomplete":incomplete}))
}

fn aggregated_shell_output(tool_use_result: &Value) -> Option<String> {
    let stdout = tool_use_result
        .get("stdout")
        .and_then(Value::as_str)
        .unwrap_or_default();
    let stderr = tool_use_result
        .get("stderr")
        .and_then(Value::as_str)
        .unwrap_or_default();

    let mut combined = String::new();
    if !stdout.is_empty() {
        combined.push_str(stdout);
    }
    if !stderr.is_empty() {
        if !combined.is_empty() {
            combined.push('\n');
        }
        combined.push_str(stderr);
    }
    if tool_use_result
        .get("interrupted")
        .and_then(Value::as_bool)
        .unwrap_or(false)
    {
        if !combined.is_empty() {
            combined.push('\n');
        }
        combined.push_str("[interrupted]");
    }

    if combined.is_empty() {
        None
    } else {
        Some(combined)
    }
}

fn file_change_item(
    tool_use_id: &str,
    tool_name: &str,
    input: &Value,
    outcome: &ToolOutcome,
) -> Value {
    let path = input
        .get("file_path")
        .or_else(|| input.get("notebook_path"))
        .and_then(Value::as_str)
        .unwrap_or_default();

    // Write creates unless the result shows it replaced existing content.
    let created = tool_name == "Write"
        && match outcome {
            ToolOutcome::Finished {
                tool_use_result, ..
            } => tool_use_result
                .as_ref()
                .and_then(|result| result.get("originalFile"))
                .is_none_or(Value::is_null),
            ToolOutcome::InProgress => true,
        };
    let diff = recorded_diff(created, outcome);
    tool_items::file_change(
        tool_use_id,
        path,
        created,
        diff.as_deref(),
        outcome.status(),
    )
}

fn recorded_diff(created: bool, outcome: &ToolOutcome) -> Option<String> {
    let ToolOutcome::Finished {
        tool_use_result: Some(result),
        ..
    } = outcome
    else {
        return None;
    };
    if created {
        return result.get("content")?.as_str().map(str::to_owned);
    }
    structured_patch(result.get("structuredPatch")?.as_array()?)
}

fn structured_patch(hunks: &[Value]) -> Option<String> {
    let mut diff = String::new();
    for hunk in hunks {
        let range = |start: &str, count: &str| -> Option<String> {
            Some(format!(
                "{},{}",
                hunk.get(start)?.as_u64()?,
                hunk.get(count)?.as_u64()?
            ))
        };
        let old = range("oldStart", "oldLines")?;
        let new = range("newStart", "newLines")?;
        diff.push_str(&format!("@@ -{old} +{new} @@\n"));
        for line in hunk.get("lines")?.as_array()? {
            diff.push_str(line.as_str()?);
            diff.push('\n');
        }
    }
    Some(diff)
}

fn web_search_item(tool_use_id: &str, input: &Value) -> Value {
    let query = input
        .get("query")
        .and_then(Value::as_str)
        .unwrap_or_default();
    json!({
        "type": "webSearch",
        "id": tool_use_id,
        "query": query,
        "action": { "type": "search", "query": query, "queries": Value::Null },
    })
}

fn mcp_tool_call_item(
    tool_use_id: &str,
    server: &str,
    tool: &str,
    input: &Value,
    outcome: &ToolOutcome,
) -> Value {
    let (result, error) = match outcome {
        ToolOutcome::InProgress => (None, None),
        ToolOutcome::Finished {
            is_error,
            result_text,
            images,
            tool_use_result,
            ..
        } => {
            let error = is_error.then(|| result_text.as_deref().unwrap_or_default());
            let content: Vec<_> = result_text
                .iter()
                .filter(|_| !*is_error)
                .map(|text| json!({"type": "text", "text": text}))
                .chain(images.iter().cloned())
                .collect();
            let structured = tool_use_result
                .as_ref()
                .and_then(|result| result.get("structuredContent"));
            let result = (!content.is_empty() || structured.is_some())
                .then(|| json!({"content": content, "structuredContent": structured}));
            (result, error)
        }
    };
    McpCall {
        id: tool_use_id,
        server,
        tool,
        status: outcome.status(),
        arguments: input,
        result: result.as_ref(),
        error,
        duration_ms: outcome.duration_ms(),
    }
    .item()
}

fn dynamic_tool_call_item(
    tool_use_id: &str,
    tool_name: &str,
    input: &Value,
    outcome: &ToolOutcome,
    images: &[Value],
) -> Value {
    let mut item = Map::new();
    item.insert("type".to_string(), json!("dynamicToolCall"));
    item.insert("id".to_string(), json!(tool_use_id));
    item.insert("namespace".to_string(), Value::Null);
    item.insert("tool".to_string(), json!(tool_name));
    item.insert("status".to_string(), json!(outcome.status()));
    item.insert("arguments".to_string(), input.clone());

    if let ToolOutcome::Finished { result_text, .. } = outcome {
        item.insert("success".to_string(), json!(!outcome.is_error()));
        let content: Vec<Value> = result_text
            .iter()
            .map(|text| json!({ "type": "inputText", "text": text }))
            .chain(
                images
                    .iter()
                    .map(|image| json!({ "type": "inputImage", "imageUrl": data_url(image) })),
            )
            .collect();
        if !content.is_empty() {
            item.insert("contentItems".to_string(), Value::Array(content));
        }
    }
    if let Some(duration_ms) = outcome.duration_ms() {
        item.insert("durationMs".to_string(), json!(duration_ms));
    }

    Value::Object(item)
}

/// Maps a TodoWrite payload onto the app's plan steps.
fn plan_notification(input: &Value) -> Option<Vec<Value>> {
    let todos = input.get("todos").and_then(Value::as_array)?;
    let plan = todos
        .iter()
        .filter_map(|todo| {
            let step = todo
                .get("content")
                .or_else(|| todo.get("activeForm"))
                .and_then(Value::as_str)?;
            let status = match todo.get("status").and_then(Value::as_str) {
                Some("completed") => "completed",
                Some("in_progress") => "inProgress",
                _ => "pending",
            };
            Some(json!({ "step": step, "status": status }))
        })
        .collect();
    Some(plan)
}

fn data_url(image: &Value) -> String {
    format!(
        "data:{};base64,{}",
        image["mimeType"].as_str().unwrap_or_default(),
        image["data"].as_str().unwrap_or_default()
    )
}

fn tool_result_images(block: &Value) -> Vec<Value> {
    let Some(Value::Array(parts)) = block.get("content") else {
        return Vec::new();
    };
    parts
        .iter()
        .filter(|part| part["type"] == "image" && part["source"]["type"] == "base64")
        .filter_map(|part| {
            let source = &part["source"];
            Some(json!({
                "type": "image",
                "mimeType": source["media_type"].as_str()?,
                "data": source["data"].as_str()?,
            }))
        })
        .collect()
}

fn tool_result_text(block: &Value) -> Option<String> {
    match block.get("content") {
        Some(Value::String(text)) if !text.is_empty() => Some(text.clone()),
        Some(Value::Array(parts)) => {
            let text = parts
                .iter()
                .filter_map(|part| part.get("text").and_then(Value::as_str))
                .collect::<Vec<_>>()
                .join("\n");
            if text.is_empty() { None } else { Some(text) }
        }
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::super::tests::{methods, translator};
    use super::*;

    #[test]
    fn bash_edits_respect_screening_and_report_missing_files() {
        let mut diff = json!({"changedFiles":["/a","/b"],"screened":true,"moreFiles":2,
            "files":[{"filePath":"/a","created":true,"hunks":[{"lines":["+a"]}]}]});
        let edits = bash_edits(&diff).unwrap();
        assert_eq!(edits["changes"].as_array().unwrap().len(), 2);
        assert!(edits["changes"][0]["diff"].is_null());
        assert_eq!(edits["incomplete"], true);
        diff["screened"] = json!(false);
        assert_eq!(bash_edits(&diff).unwrap()["changes"][0]["diff"], "a\n");
    }

    #[test]
    fn failed_tool_result_marks_the_item_failed() {
        let mut t = translator();
        t.handle(&json!({
            "type":"assistant",
            "message":{"content":[{"type":"tool_use","id":"toolu_x","name":"Bash","input":{"command":"false"}}]}
        }));

        let completed = t.handle(&json!({
            "type":"user",
            "message":{"content":[{
                "tool_use_id":"toolu_x","type":"tool_result","content":"boom","is_error":true
            }]},
            "tool_use_result":{"stdout":"","stderr":"boom","interrupted":false}
        }));

        let item = &completed.notifications[0]["params"]["item"];
        assert_eq!(item["status"], json!("failed"));
        assert!(item["exitCode"].is_null());
    }

    #[test]
    fn read_and_write_tools_map_to_native_items() {
        let mut t = translator();
        let read = t.handle(&json!({
            "type":"assistant",
            "message":{"content":[{"type":"tool_use","id":"toolu_r","name":"Read","input":{"file_path":"/a.txt"}}]}
        }));
        assert_eq!(
            read.notifications[0]["params"]["item"]["type"],
            json!("dynamicToolCall")
        );
        assert_eq!(
            read.notifications[0]["params"]["item"]["tool"],
            json!("Read")
        );

        let write = t.handle(&json!({
            "type":"assistant",
            "message":{"content":[{"type":"tool_use","id":"toolu_w","name":"Write","input":{"file_path":"/b.txt","content":"x"}}]}
        }));
        let item = &write.notifications[0]["params"]["item"];
        assert_eq!(item["type"], json!("fileChange"));
        assert_eq!(item["changes"][0]["path"], json!("/b.txt"));
        assert_eq!(item["changes"][0]["kind"]["type"], json!("add"));
    }

    #[test]
    fn file_changes_carry_the_recorded_diff() {
        let finished = |result: Value| ToolOutcome::Finished {
            is_error: false,
            result_text: None,
            tool_use_result: Some(result),
            images: Vec::new(),
            duration_ms: None,
        };
        let edit = tool_item(
            "toolu_e",
            "Edit",
            &json!({"file_path":"/a.rs"}),
            "/",
            finished(json!({
                "filePath":"/a.rs","originalFile":"x\n",
                "structuredPatch":[{"oldStart":1,"oldLines":1,"newStart":1,"newLines":1,"lines":["-x","+y"]}]
            })),
        );
        assert_eq!(
            edit["changes"][0]["diff"],
            json!("@@ -1,1 +1,1 @@\n-x\n+y\n")
        );
        let emptied = tool_item(
            "toolu_u",
            "Write",
            &json!({"file_path":"/a.rs"}),
            "/",
            finished(json!({
                "type":"update","filePath":"/a.rs","content":"","originalFile":"x\n",
                "structuredPatch":[{"oldStart":1,"oldLines":1,"newStart":0,"newLines":0,"lines":["-x"]}]
            })),
        );
        assert_eq!(
            emptied["changes"][0]["diff"],
            json!("@@ -1,1 +0,0 @@\n-x\n")
        );
        let created = tool_item(
            "toolu_w",
            "Write",
            &json!({"file_path":"/b.rs"}),
            "/",
            finished(json!({
                "type":"create","filePath":"/b.rs","content":"new\n","originalFile":null,"structuredPatch":[]
            })),
        );
        assert_eq!(created["changes"][0]["kind"]["type"], json!("add"));
        assert_eq!(created["changes"][0]["diff"], json!("new\n"));
        let notebook = tool_item(
            "toolu_n",
            "NotebookEdit",
            &json!({"notebook_path":"/c.ipynb"}),
            "/",
            finished(json!({"cell_id":"a","new_source":"x"})),
        );
        assert_eq!(notebook["changes"][0]["diff"], Value::Null);
    }

    #[test]
    fn a_successful_image_read_completes_as_an_image_view() {
        let mut t = translator();
        let started = t.handle(&json!({
            "type":"assistant",
            "message":{"content":[{"type":"tool_use","id":"toolu_i","name":"Read","input":{"file_path":"/tmp/chart.png"}}]}
        }));
        assert_eq!(
            started.notifications[0]["params"]["item"]["type"],
            json!("dynamicToolCall")
        );

        let completed = t.handle(&json!({
            "type":"user",
            "message":{"content":[{
                "tool_use_id":"toolu_i","type":"tool_result",
                "content":[{"type":"image","source":{"type":"base64","data":"iVBOR","media_type":"image/png"}}]
            }]},
            "tool_use_result":{"type":"image","file":{"base64":"iVBOR","type":"image/png"}}
        }));
        assert_eq!(methods(&completed.notifications), vec!["item/completed"]);
        assert_eq!(
            completed.notifications[0]["params"]["item"],
            json!({"type":"imageView","id":"toolu_i","path":"/tmp/chart.png",
                   "imageUrl":"data:image/png;base64,iVBOR"})
        );
    }

    #[test]
    fn a_failed_or_text_read_stays_a_tool_call() {
        for (result, is_error) in [
            (json!({"type":"image","file":{"base64":"iVBOR"}}), true),
            (
                json!({"type":"text","file":{"filePath":"/tmp/a.txt","content":"x"}}),
                false,
            ),
        ] {
            let item = tool_item(
                "toolu_r",
                "Read",
                &json!({"file_path":"/tmp/a.png"}),
                "/tmp",
                ToolOutcome::Finished {
                    is_error,
                    result_text: None,
                    tool_use_result: Some(result),
                    images: Vec::new(),
                    duration_ms: None,
                },
            );
            assert_eq!(item["type"], json!("dynamicToolCall"));
        }
    }

    #[test]
    fn tool_result_images_reach_items_and_read_pdfs_show_the_document() {
        let page = json!({"type":"image","source":{"type":"base64","data":"/9j/","media_type":"image/jpeg"}});
        let finished = |is_error: bool, result: Value| {
            let block =
                json!({"content":[{"type":"text","text":"Took a screenshot"}, page.clone()]});
            ToolOutcome::Finished {
                is_error,
                result_text: tool_result_text(&block),
                tool_use_result: Some(result),
                images: tool_result_images(&block),
                duration_ms: None,
            }
        };
        let image = json!({"type":"image","mimeType":"image/jpeg","data":"/9j/"});
        let inline = json!({"type":"inputImage","imageUrl":"data:image/jpeg;base64,/9j/"});

        let mcp = tool_item(
            "toolu_m",
            "mcp__chrome__take_screenshot",
            &json!({}),
            "/tmp",
            finished(false, json!([])),
        );
        assert_eq!(
            mcp["result"]["content"],
            json!([{"type":"text","text":"Took a screenshot"}, image])
        );

        let failed = tool_item(
            "toolu_f",
            "mcp__chrome__click",
            &json!({}),
            "/tmp",
            finished(true, json!([])),
        );
        assert_eq!(failed["error"]["message"], json!("Took a screenshot"));
        assert_eq!(failed["result"]["content"], json!([image]));

        let dynamic = tool_item(
            "toolu_d",
            "Screenshot",
            &json!({}),
            "/tmp",
            finished(false, json!([])),
        );
        assert_eq!(
            dynamic["contentItems"],
            json!([{"type":"inputText","text":"Took a screenshot"}, inline])
        );

        for kind in ["pdf", "parts"] {
            let read = tool_item(
                "toolu_r",
                "Read",
                &json!({"file_path":"report.pdf","pages":"1"}),
                "/tmp",
                finished(
                    false,
                    json!({"type":kind,"file":{"filePath":"/tmp/report.pdf"}}),
                ),
            );
            assert_eq!(read["type"], json!("dynamicToolCall"));
            assert_eq!(
                read["rcMedia"],
                json!([{"path":"/tmp/report.pdf","mimeType":"application/pdf","name":"report.pdf"}])
            );
            assert_eq!(
                read["contentItems"],
                json!([{"type":"inputText","text":"Took a screenshot"}])
            );
        }

        let unplaced = tool_item(
            "toolu_i",
            "Read",
            &json!({"file_path":"photo.jpg"}),
            "/tmp",
            finished(false, json!({"type":"image","file":{}})),
        );
        assert_eq!(unplaced["type"], json!("dynamicToolCall"));
        assert_eq!(unplaced["contentItems"][1], inline);
    }

    #[test]
    fn mcp_tool_names_split_into_server_and_tool() {
        let mut t = translator();
        let out = t.handle(&json!({
            "type":"assistant",
            "message":{"content":[{
                "type":"tool_use","id":"toolu_m","name":"mcp__peekaboo__click","input":{"x":1}
            }]}
        }));

        let item = &out.notifications[0]["params"]["item"];
        assert_eq!(item["type"], json!("mcpToolCall"));
        assert_eq!(item["server"], json!("peekaboo"));
        assert_eq!(item["tool"], json!("click"));
    }

    #[test]
    fn notification_transport_proof_never_enters_app_tool_items_or_pending_state() {
        let mut t = translator();
        let out = t.handle(&json!({
            "type":"assistant", "message":{"content":[{
                "type":"tool_use","id":"notification","name":crate::providers::claude::notification_hook::TOOL,
                "input":{"title":"Fixture","body":"Root",crate::agents::mcp::NOTIFICATION_PERMIT_FIELD:"fixture-proof"}
            }]}
        }));
        let item = &out.notifications[0]["params"]["item"];
        assert_eq!(item["arguments"], json!({"title":"Fixture","body":"Root"}));
        assert_eq!(t.pending_tools["notification"].input, item["arguments"]);
        let completed = t.handle(&json!({"type":"user","message":{"content":[{
            "type":"tool_result","tool_use_id":"notification","content":"Delivered","is_error":false
        }]}}));
        assert!(
            !serde_json::to_string(&completed.notifications)
                .unwrap()
                .contains("fixture-proof")
        );
    }

    #[test]
    fn todo_write_becomes_a_plan_update() {
        let mut t = translator();
        let out = t.handle(&json!({
            "type":"assistant",
            "message":{"content":[{
                "type":"tool_use","id":"toolu_t","name":"TodoWrite",
                "input":{"todos":[
                    {"content":"first","status":"completed"},
                    {"content":"second","status":"in_progress"},
                    {"content":"third","status":"pending"}
                ]}
            }]}
        }));

        assert_eq!(methods(&out.notifications), vec!["turn/plan/updated"]);
        let plan = &out.notifications[0]["params"]["plan"];
        assert_eq!(plan[0]["status"], json!("completed"));
        assert_eq!(plan[1]["status"], json!("inProgress"));
        assert_eq!(plan[2]["status"], json!("pending"));
    }

    #[test]
    fn an_advisor_call_is_a_live_tool_row_until_its_result_arrives() {
        let mut t = translator();
        let call = json!({"type":"server_tool_use","id":"srvtoolu_1","name":"advisor","input":{}});
        let result = json!({"type":"advisor_tool_result","tool_use_id":"srvtoolu_1",
            "content":{"type":"advisor_redacted_result","encrypted_content":"EqQB"}});
        let assistant =
            |block: Value| json!({"type":"assistant","message":{"id":"msg_1","content":[block]}});

        t.handle(&json!({"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":call}}));
        let started = t.handle(&assistant(call.clone()));
        assert_eq!(methods(&started.notifications), vec!["item/started"]);
        let item = &started.notifications[0]["params"]["item"];
        assert_eq!(item["type"], "dynamicToolCall");
        assert_eq!(item["id"], "srvtoolu_1");
        assert_eq!(item["tool"], "advisor");
        assert_eq!(item["status"], "inProgress");
        let checkpoint = t.live_checkpoint().unwrap();
        assert_eq!(checkpoint["liveItems"][0]["item"]["id"], "srvtoolu_1");

        let completed = t.handle(&assistant(result));
        assert_eq!(methods(&completed.notifications), vec!["item/completed"]);
        let item = &completed.notifications[0]["params"]["item"];
        assert_eq!(item["status"], "completed");
        assert_eq!(item["success"], true);
        assert!(item.get("contentItems").is_none());
        assert_eq!(t.live_checkpoint().unwrap()["liveItems"], json!([]));

        let text = t.handle(&assistant(json!({"type":"text","text":"done"})));
        assert_eq!(text.notifications[0]["params"]["item"]["id"], "msg_1#2");
    }

    #[test]
    fn only_the_advisor_server_tool_becomes_a_row() {
        let mut t = translator();
        let out = t.handle(&json!({"type":"assistant","message":{"id":"msg_1","content":[
            {"type":"server_tool_use","id":"srvtoolu_2","name":"web_search","input":{"query":"x"}}]}}));
        assert!(out.notifications.is_empty());
    }
}
