use super::input_writer::Replies;
use super::{ClaudeNotification, ClaudeSupervisor};
use crate::edits::Work;
use serde_json::{Value, json};
use std::path::PathBuf;

pub(super) const REGISTRATION: &str = "work-reports";
const TOOLS: &str = "Bash|Edit|Write|NotebookEdit|EnterWorktree|ExitWorktree";
const ANSWER_WAIT_SECONDS: f64 = 0.1;

pub(crate) struct AgentWork {
    pub(crate) item: String,
    pub(crate) work: Work,
    pub(crate) background: Option<String>,
    pub(crate) started_at_ms: Option<i64>,
}

impl AgentWork {
    fn new(item: &Value, input: &Value, report: &Value) -> Option<Self> {
        let work = Work {
            folder: report["cwd"].as_str().map(PathBuf::from),
            command: input["command"].as_str().unwrap_or_default().to_owned(),
            files: [&input["file_path"], &input["notebook_path"]]
                .into_iter()
                .filter_map(Value::as_str)
                .map(PathBuf::from)
                .collect(),
        };
        (!work.command.is_empty() || !work.files.is_empty()).then_some(Self {
            item: item.as_str()?.to_owned(),
            work,
            background: report["tool_response"]["backgroundTaskId"]
                .as_str()
                .map(str::to_owned),
            started_at_ms: report["duration_ms"]
                .as_i64()
                .map(|duration| crate::time::unix_millis() - duration),
        })
    }

    fn unreported(frame: &Value) -> Vec<Self> {
        if frame["type"] != "assistant" || !frame["parent_tool_use_id"].is_string() {
            return Vec::new();
        }
        let blocks = frame["message"]["content"].as_array();
        blocks
            .into_iter()
            .flatten()
            .filter(|block| {
                block["type"] == "tool_use"
                    && block["name"]
                        .as_str()
                        .is_some_and(|name| TOOLS.split('|').any(|tool| tool == name))
            })
            .filter_map(|block| Self::new(&block["id"], &block["input"], &Value::Null))
            .collect()
    }
}

pub(super) fn register(replies: &Replies) {
    let reports = json!([{
        "matcher": TOOLS,
        "hookCallbackIds": [REGISTRATION],
        "timeout": ANSWER_WAIT_SECONDS,
    }]);
    replies.send(&json!({
        "type": "control_request",
        "request_id": REGISTRATION,
        "request": {
            "subtype": "initialize",
            "hooks": {"PostToolUse": reports, "PostToolUseFailure": reports},
        },
    }));
}

pub(super) fn is_registered(response: &Value) -> bool {
    response["subtype"] == "success" && response["response"]["hooks_applied"] == true
}

pub(super) fn is_report(frame: &Value) -> bool {
    frame["type"] == "control_request" && frame["request"]["subtype"] == "hook_callback"
}

pub(super) fn answer(replies: &Replies, report: &Value) {
    replies.send(&json!({
        "type": "control_response",
        "response": {
            "subtype": "success",
            "request_id": report["request_id"],
            "response": {},
        },
    }));
}

impl ClaudeSupervisor {
    pub(super) async fn report_agent_work(
        &self,
        thread_id: &str,
        process_group_id: i32,
        frame: &Value,
    ) -> bool {
        let report = &frame["request"]["input"];
        let is_reported = is_report(frame) && report["agent_id"].is_string();
        let done = if is_reported {
            let (item, input) = (&report["tool_use_id"], &report["tool_input"]);
            AgentWork::new(item, input, report).into_iter().collect()
        } else {
            AgentWork::unreported(frame)
        };
        if done.is_empty() || (!is_reported && self.reports_work(thread_id, process_group_id).await)
        {
            return is_reported;
        }
        for work in done {
            let _ = self
                .deliver_notification(ClaudeNotification::AgentWork {
                    thread: thread_id.to_owned(),
                    work,
                })
                .await;
        }
        is_reported
    }

    async fn reports_work(&self, thread_id: &str, process_group_id: i32) -> bool {
        self.runtimes
            .lock()
            .await
            .get(thread_id)
            .is_some_and(|runtime| {
                runtime.process_group_id == process_group_id && runtime.reports_work
            })
    }
}
