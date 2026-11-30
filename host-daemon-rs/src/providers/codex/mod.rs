pub(crate) mod daemon;
pub(crate) mod package;
pub(crate) mod router;
pub(crate) mod user_text;

pub(crate) fn is_codex_thread_id(thread_id: &str) -> bool {
    !crate::providers::claude::is_claude_thread_id(thread_id)
        && !crate::providers::antigravity::is_antigravity_thread_id(thread_id)
}
