use serde::{Deserialize, Serialize};

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum InputActivity {
    Idle,
    Background,
    Running(String),
    Pending,
}

impl InputActivity {
    pub(crate) fn accepts_start(&self) -> bool {
        matches!(self, Self::Idle | Self::Background)
    }
}

pub(crate) mod antigravity;
pub(crate) mod child_env;
pub mod claude;
pub mod codex;
pub(crate) mod dictation;
pub(crate) mod external;
pub(crate) mod input;
pub(crate) mod queued_messages;
pub(crate) mod router;
pub(crate) mod session_context;
mod tool_items;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) enum Provider {
    Codex,
    Claude,
}

impl Provider {
    pub(crate) fn as_str(self) -> &'static str {
        match self {
            Provider::Claude => "claude",
            Provider::Codex => "codex",
        }
    }
}

#[derive(Clone, Copy, Debug, Deserialize, Serialize, PartialEq, Eq, Hash)]
#[serde(rename_all = "camelCase")]
pub(crate) enum ConversationProvider {
    Codex,
    Claude,
    Antigravity,
}

impl ConversationProvider {
    pub(crate) fn for_thread(thread: &str) -> Self {
        if antigravity::is_antigravity_thread_id(thread) {
            Self::Antigravity
        } else if claude::is_claude_thread_id(thread) {
            Self::Claude
        } else {
            Self::Codex
        }
    }

    pub(crate) fn native_model(self, model: &str) -> &str {
        match self {
            Self::Antigravity => model.strip_prefix("antigravity/").unwrap_or(model),
            Self::Codex | Self::Claude => model,
        }
    }

    pub(crate) fn as_str(self) -> &'static str {
        match self {
            Self::Codex => "codex",
            Self::Claude => "claude",
            Self::Antigravity => "antigravity",
        }
    }
}

#[cfg(test)]
pub(crate) fn recorded_edit_hunk(old: &str, new: &str) -> Option<String> {
    tool_items::single_hunk(old, new)
}
