use serde_json::{Value, json};
use std::io::Write;
use std::path::Path;
use std::time::Duration;

use crate::providers::session_context::{
    REMOTE_CODER_CONTEXT, SPOKEN_INPUT_CONTEXT, VOICE_CALL_AGENT_CONTEXT, VOICE_CONTINUITY_CONTEXT,
};

fn session_context() -> String {
    [
        REMOTE_CODER_CONTEXT,
        &format!("You are working in RemoteCoder. {VOICE_CONTINUITY_CONTEXT}"),
        "\
Text you write between tool calls reaches the user only as a short summary. \
When they need something exactly as written before your final answer, such as \
code, a command or an exact value, send it with SendUserMessage. Keep routine \
updates as plain text.",
        SPOKEN_INPUT_CONTEXT,
        "\
Put code, raw URLs, tables, and long identifiers \
after that lead when needed for the written chat.",
        VOICE_CALL_AGENT_CONTEXT,
    ]
    .join("\n")
}

pub(crate) fn conversation_hooks(executable: &Path, mcp_config: &Path) -> Value {
    json!([{"hooks":[
        {"type":"command", "command":executable, "timeout":10, "args":["claude-session-context"]},
        links_hook(executable, mcp_config),
    ]}])
}

pub(crate) fn job_hooks(executable: &Path, mcp_config: &Path) -> Value {
    json!([{"hooks":[links_hook(executable, mcp_config)]}])
}

fn links_hook(executable: &Path, mcp_config: &Path) -> Value {
    json!({
        "type":"command", "command":executable, "timeout":10,
        "args":["claude-conversation-links", "--mcp-config", mcp_config]
    })
}

pub(crate) fn run() -> i32 {
    match writeln!(std::io::stdout(), "{}", output()) {
        Ok(()) => 0,
        Err(_) => 1,
    }
}

pub(crate) async fn run_conversation_links(mcp_config: &Path) -> i32 {
    let response = super::runtime_callback::post(
        mcp_config,
        "/mcp/conversation-links",
        &json!({}),
        Duration::from_secs(2),
    )
    .await;
    let Some(links) = response
        .as_ref()
        .and_then(|response| response["conversationLinks"].as_str())
    else {
        return 0;
    };
    match writeln!(std::io::stdout(), "{}", hook_output(links)) {
        Ok(()) => 0,
        Err(_) => 1,
    }
}

fn hook_output(context: &str) -> Value {
    json!({"hookSpecificOutput":{
        "hookEventName":"SessionStart",
        "additionalContext":context,
    }})
}

fn output() -> Value {
    hook_output(&session_context())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_session_start_output_carries_the_remote_coder_context() {
        let output = output();
        let hook = &output["hookSpecificOutput"];
        assert_eq!(hook["hookEventName"], "SessionStart");
        let context = hook["additionalContext"].as_str().unwrap();
        assert!(context.contains(REMOTE_CODER_CONTEXT));
    }
}
