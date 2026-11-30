use serde_json::{Value, json};

pub(super) struct CommandExecution<'a> {
    pub id: &'a str,
    pub command: &'a str,
    pub cwd: &'a str,
    pub process_id: Option<&'a str>,
    pub status: &'a str,
    pub output: Option<&'a str>,
    pub exit_code: Option<i64>,
    pub duration_ms: Option<i64>,
}

impl CommandExecution<'_> {
    pub(super) fn item(&self) -> Value {
        json!({
            "type": "commandExecution", "id": self.id,
            "command": self.command, "cwd": self.cwd, "processId": self.process_id,
            "status": self.status, "commandActions": [], "aggregatedOutput": self.output,
            "exitCode": self.exit_code, "durationMs": self.duration_ms,
        })
    }
}

pub(super) fn file_change(
    id: &str,
    path: &str,
    added: bool,
    diff: Option<&str>,
    status: &str,
) -> Value {
    let kind = if added {
        json!({"type": "add"})
    } else {
        json!({"type": "update", "movePath": null})
    };
    json!({
        "type": "fileChange", "id": id, "status": status,
        "changes": [{"path": path, "kind": kind, "diff": diff}],
    })
}

pub(super) fn unified_diff(path: &str, old: Option<&str>, new: &str, line: usize) -> String {
    let old_name = old.map_or_else(|| "/dev/null".into(), |_| format!("a/{path}"));
    let old_count = old.map_or(0, |text| text.lines().count());
    let new_count = new.lines().count();
    let old_line = if old_count == 0 {
        line.saturating_sub(1)
    } else {
        line
    };
    let new_line = if new_count == 0 {
        line.saturating_sub(1)
    } else {
        line
    };
    let mut diff = format!(
        "--- {old_name}\n+++ b/{path}\n@@ -{old_line},{old_count} +{new_line},{new_count} @@\n"
    );
    for (prefix, text) in [('-', old.unwrap_or_default()), ('+', new)] {
        for line in text.lines() {
            diff.push(prefix);
            diff.push_str(line);
            diff.push('\n');
        }
        if !text.is_empty() && !text.ends_with('\n') {
            diff.push_str("\\ No newline at end of file\n");
        }
    }
    diff
}

pub(super) struct McpCall<'a> {
    pub id: &'a str,
    pub server: &'a str,
    pub tool: &'a str,
    pub status: &'a str,
    pub arguments: &'a Value,
    pub result: Option<&'a Value>,
    pub error: Option<&'a str>,
    pub duration_ms: Option<i64>,
}

impl McpCall<'_> {
    pub(super) fn item(&self) -> Value {
        let mut item = json!({
            "type": "mcpToolCall", "id": self.id, "server": self.server,
            "tool": self.tool, "status": self.status, "arguments": self.arguments,
        });
        if let Some(result) = self.result {
            item["result"] = result.clone();
        }
        if let Some(error) = self.error {
            item["error"] = json!({"message": error});
        }
        if let Some(duration) = self.duration_ms {
            item["durationMs"] = json!(duration);
        }
        item
    }
}
