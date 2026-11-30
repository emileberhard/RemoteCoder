mod acp;
mod migration;
mod provider;
mod quota;
mod settings;
mod store;
mod timeline;
mod wire;

#[cfg(test)]
pub(crate) mod tests;

pub(crate) use provider::{Antigravity, AntigravityEvent, JobRefusal, JobTurn, TurnRequest};
pub(crate) use settings::AntigravitySettings;

const THREAD_PREFIX: &str = "antigravity_";
pub(crate) const NEON_MODEL: &str = "gemini-4-neon";
pub(crate) const CLIENT_PROVIDERS_HEADER: &str = "x-remotecoder-agent-providers";

pub(crate) fn is_antigravity_thread_id(thread_id: &str) -> bool {
    thread_id.starts_with(THREAD_PREFIX)
}

fn valid_thread_id(thread_id: &str) -> bool {
    thread_id
        .strip_prefix(THREAD_PREFIX)
        .is_some_and(crate::ids::is_session_uuid)
}

fn bounded_prefix(text: &str, max_bytes: usize) -> &str {
    let mut end = text.len().min(max_bytes);
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    &text[..end]
}

fn new_thread_id() -> String {
    format!("{THREAD_PREFIX}{}", crate::ids::new_session_uuid())
}

pub(crate) fn client_accepts(header: Option<&str>) -> bool {
    header.is_some_and(|value| {
        value
            .split(',')
            .any(|provider| provider.trim().eq_ignore_ascii_case("antigravity"))
    })
}
