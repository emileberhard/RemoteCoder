use std::path::Path;

use anyhow::{Context, Result, ensure};
use serde_json::{Map, Value};

use crate::storage::private_state;

const SETTINGS: &str = "antigravity-cli/settings.json";
const MAX_SETTINGS_BYTES: u64 = 1 << 20;

pub(super) fn enforce(profile_dir: &Path) -> Result<()> {
    let path = profile_dir.join(SETTINGS);
    let mut settings = match read(&path)? {
        Some(settings) => settings,
        None => Map::new(),
    };
    if settings.get("toolPermission").and_then(Value::as_str) == Some("strict") {
        return Ok(());
    }
    settings.insert("toolPermission".into(), Value::String("strict".into()));
    private_state::replace(&path, &serde_json::to_vec_pretty(&Value::Object(settings))?)?;
    let written = read(&path)?.context("Antigravity tool policy did not persist")?;
    ensure!(
        written.get("toolPermission").and_then(Value::as_str) == Some("strict"),
        "Antigravity tool policy did not persist"
    );
    Ok(())
}

fn read(path: &Path) -> Result<Option<Map<String, Value>>> {
    let bytes = match private_state::read_bounded(path, MAX_SETTINGS_BYTES) {
        Ok(Some(bytes)) => bytes,
        Ok(None) => return Ok(None),
        Err(error) => anyhow::bail!("{} is unreadable: {error:?}", path.display()),
    };
    match serde_json::from_slice::<Value>(&bytes)
        .with_context(|| format!("{} is not JSON", path.display()))?
    {
        Value::Object(settings) => Ok(Some(settings)),
        _ => anyhow::bail!("{} must hold a JSON object", path.display()),
    }
}
