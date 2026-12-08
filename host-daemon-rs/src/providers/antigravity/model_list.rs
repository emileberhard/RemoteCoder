use std::collections::BTreeSet;
use std::path::Path;
use std::process::Stdio;
use std::time::Duration;

use serde::Deserialize;
use serde_json::{Map, Value, json};

use super::routes::RouterModels;
use super::settings::AntigravitySettings;

const POLICY: &str = "config/remotecoder.json";
const AGY_CONFIG: &str = "config/config.json";
const AGY_MODELS_LIMIT: Duration = Duration::from_secs(30);

#[derive(Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct Policy {
    auto_compact_tokens: u64,
}

pub(super) fn auto_compact_tokens(profile_dir: &Path) -> Result<u64, String> {
    let path = profile_dir.join(POLICY);
    let text = std::fs::read_to_string(&path).map_err(|error| {
        format!(
            "Gemini router turns need {} with autoCompactTokens: {error}",
            path.display()
        )
    })?;
    match serde_json::from_str::<Policy>(&text) {
        Ok(Policy {
            auto_compact_tokens: tokens @ 1..,
        }) => Ok(tokens),
        Ok(_) => Err(format!(
            "{}: autoCompactTokens must be positive",
            path.display()
        )),
        Err(error) => Err(format!("{}: {error}", path.display())),
    }
}

pub(super) fn entries(models: &RouterModels, efforts: &[String], compact_at: u64) -> Vec<Value> {
    models
        .iter()
        .flat_map(|(id, model)| {
            let entry = |model_id: String| {
                json!({
                    "modelId": model_id,
                    "maxTokens": model.window_tokens.min(compact_at + model.output_tokens),
                    "maxOutputTokens": model.output_tokens,
                })
            };
            if model.thinking && !efforts.is_empty() {
                efforts
                    .iter()
                    .map(|effort| entry(format!("{id}-{effort}")))
                    .collect()
            } else {
                vec![entry(id.clone())]
            }
        })
        .collect()
}

pub(super) async fn known_to_agy(
    settings: &AntigravitySettings,
    account: &str,
    gateway: (&str, &str),
    mut list: Vec<Value>,
) -> Result<Vec<Value>, String> {
    loop {
        let named = agy_names(settings, account, gateway, &list).await?;
        let offered = list.len();
        list.retain(|entry| {
            entry["modelId"]
                .as_str()
                .is_some_and(|id| named.contains(id))
        });
        if list.is_empty() {
            return Err("agy models: none of the router's Gemini models".to_owned());
        }
        if list.len() == offered {
            return Ok(list);
        }
    }
}

async fn agy_names(
    settings: &AntigravitySettings,
    account: &str,
    (url, key): (&str, &str),
    list: &[Value],
) -> Result<BTreeSet<String>, String> {
    let describe = |error: &dyn std::fmt::Display| format!("agy models: {error}");
    let home = tempfile::tempdir().map_err(|error| describe(&error))?;
    let config = home.path().join(".gemini").join(AGY_CONFIG);
    std::fs::create_dir_all(config.parent().expect("agy config path has a parent"))
        .map_err(|error| describe(&error))?;
    std::fs::write(&config, json!({"models": {"list": list}}).to_string())
        .map_err(|error| describe(&error))?;
    let output = tokio::time::timeout(
        AGY_MODELS_LIMIT,
        super::acp::agy_command(settings, account)
            .current_dir(home.path())
            .env("HOME", home.path())
            .env("AGY_LLM_GATEWAY_URL", url)
            .env("AGY_LLM_GATEWAY_API_KEY", key)
            .arg("models")
            .stdout(Stdio::piped())
            .output(),
    )
    .await
    .map_err(|_| describe(&"no answer"))?
    .map_err(|error| describe(&error))?;
    if !output.status.success() {
        return Err(describe(&output.status));
    }
    Ok(named_by_agy(&String::from_utf8_lossy(&output.stdout)))
}

fn named_by_agy(listing: &str) -> BTreeSet<String> {
    listing
        .lines()
        .filter_map(|line| line.split_once('\t'))
        .filter(|(id, name)| id != name)
        .map(|(id, _)| id.to_owned())
        .collect()
}

pub(super) fn install(profile_dir: &Path, list: Vec<Value>) -> Result<(), String> {
    let path = profile_dir.join(AGY_CONFIG);
    let describe = |error: &dyn std::fmt::Display| format!("{}: {error}", path.display());
    let mut config: Map<String, Value> = match std::fs::read(&path) {
        Ok(bytes) => serde_json::from_slice(&bytes).map_err(|error| describe(&error))?,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Map::new(),
        Err(error) => return Err(describe(&error)),
    };
    let models = json!({ "list": list });
    if config.get("models") == Some(&models) {
        return Ok(());
    }
    config.insert("models".to_owned(), models);
    let bytes = serde_json::to_vec_pretty(&config).map_err(|error| describe(&error))?;
    let parent = path.parent().expect("agy config path has a parent");
    std::fs::create_dir_all(parent).map_err(|error| describe(&error))?;
    crate::storage::private_state::replace(&path, &bytes).map_err(|error| describe(&error))
}

#[cfg(test)]
mod tests {
    use super::named_by_agy;

    #[test]
    fn agy_names_only_the_models_it_knows() {
        let listing = "gemini-4-neon-high\tGemini 4 Neon (High)\ngemini-2.5-flash-lite-low\tgemini-2.5-flash-lite-low\n";
        assert_eq!(
            named_by_agy(listing).into_iter().collect::<Vec<_>>(),
            ["gemini-4-neon-high"]
        );
    }
}
