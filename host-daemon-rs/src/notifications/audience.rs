use serde_json::Value;

use crate::providers::claude::session_uuid_from_thread_id;

pub(crate) enum Audience<'a> {
    Global,
    Thread(&'a str),
    Invalid(&'static str),
}

pub(crate) fn audience(message: &Value) -> Audience<'_> {
    let method = message["method"].as_str().unwrap_or_default();
    if matches!(
        method,
        "turn/started"
            | "turn/completed"
            | "thread/started"
            | "thread/closed"
            | "thread/deleted"
            | "thread/archived"
            | "thread/unarchived"
            | "thread/status/changed"
            | "thread/name/updated"
            | "thread/settings/updated"
            | "thread/history/invalidated"
            | "thread/compacted"
            | "conversation/questions/changed"
            | "conversation/marks/changed"
            | "conversation/changed"
            | "directory/favorites/changed"
            | "preferences/changed"
            | "visual/state/changed"
            | "daemon/activeTurnsChanged"
            | "daemon/ready"
            | "account/updated"
            | "account/rateLimits/updated"
            | "host/state/changed"
    ) {
        return Audience::Global;
    }
    let thread = message.pointer("/params/threadId").and_then(Value::as_str);
    if method == "gateway/warning" && thread.is_none() {
        return Audience::Global;
    }
    if method == "item/shellEdits"
        && thread.is_some_and(|id| !id.is_empty() && session_uuid_from_thread_id(id).is_none())
    {
        return Audience::Global;
    }
    if method.starts_with("item/")
        || matches!(
            method,
            "turn/plan/updated"
                | "turn/diff/updated"
                | "thread/tokenUsage/updated"
                | "thread/queue/changed"
                | "error"
                | "daemon/claudeStderr"
                | "gateway/warning"
        )
    {
        return thread
            .filter(|thread| !thread.is_empty())
            .map_or(Audience::Invalid("missingThreadId"), Audience::Thread);
    }
    Audience::Invalid("unsupportedMethod")
}
