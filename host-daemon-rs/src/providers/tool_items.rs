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

pub(super) fn single_hunk(old: &str, new: &str) -> Option<String> {
    if old == new {
        return None;
    }
    let old: Vec<_> = old.split_inclusive('\n').collect();
    let new: Vec<_> = new.split_inclusive('\n').collect();
    let leading = old.iter().zip(&new).take_while(|(a, b)| a == b).count();
    let trailing = old[leading..]
        .iter()
        .rev()
        .zip(new[leading..].iter().rev())
        .take_while(|(a, b)| a == b)
        .count();
    let from = leading.saturating_sub(3);
    let old_end = old.len() - trailing;
    let new_end = new.len() - trailing;
    let context = trailing.min(3);
    let old_count = old_end + context - from;
    let new_count = new_end + context - from;
    let old_start = from + usize::from(old_count != 0);
    let new_start = from + usize::from(new_count != 0);
    let mut diff = format!("@@ -{old_start},{old_count} +{new_start},{new_count} @@\n");
    for (prefix, lines) in [
        (' ', &old[from..leading]),
        ('-', &old[leading..old_end]),
        ('+', &new[leading..new_end]),
        (' ', &old[old_end..old_end + context]),
    ] {
        for line in lines {
            diff.push(prefix);
            diff.push_str(line);
            if !line.ends_with('\n') {
                diff.push_str("\n\\ No newline at end of file\n");
            }
        }
    }
    Some(diff)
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
