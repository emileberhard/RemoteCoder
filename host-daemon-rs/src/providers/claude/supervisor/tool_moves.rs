use super::{ClaudeRuntime, ClaudeSupervisor};
use serde_json::json;
use std::sync::Arc;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) enum RunningTools {
    #[default]
    Finish,
    MoveToBackground,
}

impl ClaudeRuntime {
    pub(super) fn claim_tool_moves(&mut self) -> Vec<String> {
        let unconsumed = self.input.unconsumed().clone();
        let Some(turn) = self.running_turn_mut() else {
            return Vec::new();
        };
        turn.waiting_messages.retain(|id| unconsumed.holds(id));
        if turn.waiting_messages.is_empty() {
            return Vec::new();
        }
        turn.translator.claim_movable_tools()
    }
}

impl ClaudeSupervisor {
    pub(super) async fn move_tools_for(
        self: &Arc<Self>,
        thread_id: &str,
        process_group_id: i32,
        input_id: String,
    ) {
        let tools = {
            let mut runtimes = self.runtimes.lock().await;
            let Some(runtime) = runtimes
                .get_mut(thread_id)
                .filter(|runtime| runtime.process_group_id == process_group_id)
            else {
                return;
            };
            if let Some(turn) = runtime.running_turn_mut() {
                turn.waiting_messages.push(input_id);
            }
            runtime.claim_tool_moves()
        };
        self.move_tools(thread_id, process_group_id, tools);
    }

    pub(super) fn move_tools(
        self: &Arc<Self>,
        thread_id: &str,
        process_group_id: i32,
        tools: Vec<String>,
    ) {
        if tools.is_empty() {
            return;
        }
        let supervisor = Arc::clone(self);
        let thread_id = thread_id.to_owned();
        self.io_tasks.spawn("Claude tool move", async move {
            for tool in tools {
                let reply = supervisor
                    .runtime_control(
                        &thread_id,
                        process_group_id,
                        json!({"subtype": "background_tasks", "tool_use_id": tool}),
                    )
                    .await;
                supervisor.journal.runtime(
                    "tool_move",
                    json!({
                        "threadId": thread_id,
                        "pid": process_group_id,
                        "toolUseId": tool,
                        "moved": reply.as_ref().ok().map(|reply| reply["backgrounded"] == true),
                        "error": reply.err().map(|error| error.message),
                    }),
                );
            }
            Ok(())
        });
    }
}

#[cfg(test)]
mod tests;
