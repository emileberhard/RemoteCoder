use std::collections::HashMap;

const INHERITED_ENV_KEYS: [&str; 4] = ["HOME", "USER", "SHELL", "LANG"];

pub(crate) fn child_env() -> HashMap<String, String> {
    child_env_from(|key| std::env::var(key).ok())
}

pub(crate) fn child_env_from(
    value_for: impl Fn(&str) -> Option<String>,
) -> HashMap<String, String> {
    let mut env: HashMap<String, String> = HashMap::new();

    for key in INHERITED_ENV_KEYS {
        if let Some(value) = value_for(key)
            && !value.trim().is_empty()
        {
            env.insert(key.to_string(), value);
        }
    }

    // The inherited PATH keeps the agent tools available after env_clear.
    let path = value_for("PATH")
        .filter(|path| !path.trim().is_empty())
        .unwrap_or_else(|| "/usr/bin:/bin:/usr/sbin:/sbin".into());
    env.insert("PATH".to_string(), path);

    // Non-interactive output only.
    env.insert("TERM".to_string(), "dumb".to_string());

    env
}
